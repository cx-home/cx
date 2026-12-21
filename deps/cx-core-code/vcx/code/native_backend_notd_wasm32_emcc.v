@[has_globals]
module code

import cx
import os
import time
import dl
import sync
import strings
import math
import hash.fnv1a

// ── the native backend (cx-private#1836 step 3: hot functions compiled) ────────
//
// A compiled def (compiled_def.v) whose tree stays inside the native subset is
// translated, once it is hot, to a C function specialised on the shapes its
// arguments arrived with, built by the system C compiler into a shared library
// and loaded. A later call whose arguments have those shapes runs the native
// function. The subset's values are:
//
//   int, float, bool  — i64 / double / int in C;
//   a record          — a map whose keys are strings and whose values are
//                       themselves native values: a C array of 8-byte slots
//                       in key order;
//   a collection      — a sequence or an array whose items share one native
//                       shape: a C (length, slots) pair.
//
// and its forms: literals; its parameters, the defining scope's bound names
// and the names its [?let] / [?loop] / [?for] / [?reduce] bind; the arithmetic
// and comparison heads; [?if], [and] / [or]; [break] / [continue]; `.name`
// reads of a record; map literals with string keys (records); [?for] /
// [?for-array] over collections and $range with generator, ($i, $x) over
// [?enumerate], [where], [= …] and [take N] clauses yielding numbers or
// records; [?reduce] with its step inlined; sqrt, pow, idiv, mod, not, count,
// sum, first; and calls to other compiled pure defs, inlined.
//
// THE BAIL RULE is the compiled tree's: the native function answers only the
// success path, typed as it was specialised. An int overflow, an inexact or
// zero-divisor int division, a float division by zero, a loop body that ends
// without [break] / [continue], the first of an empty collection, a pending
// signal — the function answers BAIL and the call re-runs on the compiled
// tree, then the walker, from the start. Only pure defs compile, so the re-run
// observes nothing.
//
// EXACTNESS. Every float operation is the one the walker performs, in its
// order: + folds from 0.0 (so -0.0 + -0.0 is +0.0, as float_pair_fast_op
// answers), * from 1.0, - and / left to right; the library calls (pow, sqrt)
// are the evaluator's own V functions reached through pointers; the C
// compiler runs with -ffp-contract=off, so no a*b+c is fused. A record or a
// collection the function answers unchanged from its arguments is answered as
// the very node it was given; one it builds is built as the compiled tree
// builds it (mk_entry over string keys; the array or sequence element).
//
// BUILDING. The C source is generated in memory; its 64-bit FNV-1a hash names
// the library in the user cache (<cache>/cx-native/<hash>.dylib), so a
// program's second run loads what its first built. The build runs on a
// background thread: until it lands the call keeps the compiled tree, so no
// call ever waits for the compiler. No C compiler, an unwritable cache or a
// failed build leaves the def on the compiled tree for good. CX_NATIVE=0
// turns the backend off (the differ it is checked against); CX_NATIVE=sync
// builds on the calling thread.

const native_off = os.getenv('CX_NATIVE') == '0'

// CX_NATIVE=sync builds on the calling thread after two runs: the probes and
// tests that must see the native answer on a short run
const native_sync = os.getenv('CX_NATIVE') == 'sync'

// CX_NATIVE_TRACE=1 names each library and each refusal on stderr
const native_trace = os.getenv('CX_NATIVE_TRACE') != ''

// CX_NATIVE_STRICT=1 (cx-private#2045): the native DONE check. Every def run
// that leaves native code — the walker running a def, the compiled tree
// running one the generator refused or whose native run bailed, a native
// run's 'cn' host site (the compiled tree evaluating one node the subset has
// no arm for) — is noted once (native_fall); at exit, after the output is
// flushed, the first is named on stderr ('cx-native: fell back at …', and
// '… and N more'; CX_NATIVE_STRICT=list names every one) and the process
// exits 3. `cx build --native --native-only` runs the built executable so, with
// the training run's arguments, and refuses the build on a fall. A
// top-level form is the walker's until the program's top compiles native,
// so it is noted only under CX_NATIVE_STRICT=top.
const native_strict = os.getenv('CX_NATIVE_STRICT')

// CX_STRICT_FALLBACK=1 (fused_strict.v) arms the same check: one flag refuses both fall-backs
const native_strict_on = (native_strict != '' && native_strict != '0')
	|| os.getenv('CX_STRICT_FALLBACK') !in ['', '0']

const native_strict_top = native_strict == 'top'

struct NativeFall {
	what string
	why  string
}

__global (
	g_native_falls_mu  = sync.new_mutex()
	g_native_falls     []NativeFall
	g_native_falls_set bool
	// g_native_fall_why: a compiled def's last reason it did not run native
	// (its refusal at generation, its run's bail), read when its compiled
	// tree runs it
	g_native_fall_why = map[u64]string{}
)

// native_fall notes one run outside native code: WHAT names the def or form
// (its name and the position of the call that ran it), WHY the reason
fn native_fall(what string, why string) {
	g_native_falls_mu.lock()
	for f in g_native_falls {
		if f.what == what && f.why == why {
			g_native_falls_mu.unlock()
			return
		}
	}
	if g_native_falls.len < 10000 {
		g_native_falls << NativeFall{
			what: what
			why:  why
		}
	}
	if !g_native_falls_set {
		g_native_falls_set = true
		C.atexit(native_strict_exit)
	}
	g_native_falls_mu.unlock()
}

// native_fall_form: a form (not a def) ran outside native code
fn native_fall_form(what string, why string) {
	native_fall(what, why)
}

// native_top_why: the reason a top-level form ran on the walker (cx-private#1934
// family D) — it did not compile, or its native run's noted reason
fn native_top_why(cd &CompiledDef) string {
	if isnil(cd) {
		return 'ran on the walker (it does not compile)'
	}
	g_native_falls_mu.lock()
	noted := g_native_fall_why[u64(voidptr(cd))] or { '' }
	g_native_falls_mu.unlock()
	if noted != '' {
		return 'ran on the walker: ${noted}'
	}
	return 'ran on the walker (its native run declined)'
}

// native_fall_note keeps CD's reason for not running native (strict only)
fn native_fall_note(cd &CompiledDef, why string) {
	g_native_falls_mu.lock()
	g_native_fall_why[u64(voidptr(cd))] = why
	g_native_falls_mu.unlock()
}

// native_fall_cd: compiled def CD ran on its compiled tree (WHY the path
// that took it there; its noted reason added when one was kept)
fn native_fall_cd(cd &CompiledDef, why string, env &MatchEnv) {
	g_native_falls_mu.lock()
	noted := g_native_fall_why[u64(voidptr(cd))] or { '' }
	g_native_falls_mu.unlock()
	nm := if cd.sname != '' { cd.sname } else { native_fall_site_name(env) }
	native_fall(nm + native_fall_site_at(env), if noted != '' { '${why}: ${noted}' } else { why })
}

// native_fall_walk: the walker ran a def (or a [?fn]) — named by the call
// that ran it, the innermost walked call on this thread
fn native_fall_walk(why string, env &MatchEnv) {
	native_fall(native_fall_site_name(env) + native_fall_site_at(env), why)
}

fn native_fall_site_name(env &MatchEnv) string {
	if !isnil(env) && !isnil(env.frame_pool) {
		fp := env.frame_pool
		if fp.hsite.name != '' && fp.hdepth == fp.calls.len {
			return fp.hsite.name
		}
		if fp.calls.len > 0 {
			return fp.calls.last().name
		}
	}
	return '(top level)'
}

fn native_fall_site_at(env &MatchEnv) string {
	if !isnil(env) && !isnil(env.frame_pool) {
		fp := env.frame_pool
		mut c := CallSite{}
		if fp.hsite.name != '' && fp.hdepth == fp.calls.len {
			c = fp.hsite
		} else if fp.calls.len > 0 {
			c = fp.calls.last()
		}
		if c.line > 0 {
			return ' (called at ${c.line}:${c.col})'
		}
	}
	return ''
}

// native_site_enter: under CX_NATIVE_STRICT, a def native code calls at a host
// site (NAME at LINE:COL) is the call a fall of that def names
// (native_fall_site_name) while no walked call is pushed above it — the
// walker's own call of a def pushes its frame, a native site's does not
// (cx-private#1934 family D: [$say …] in a native top-level form names say
// and its call, as the walker's call of it did). The thread's previous site
// is answered for native_site_leave; ok false — nothing was kept
fn native_site_enter(env &MatchEnv, name string, line int, col int) (CallSite, int, bool) {
	if !native_strict_on || isnil(env) || isnil(env.frame_pool) {
		return CallSite{}, 0, false
	}
	mut fp := unsafe { env.frame_pool }
	old, od := fp.hsite, fp.hdepth
	fp.hsite = CallSite{
		name: name
		line: line
		col:  col
	}
	fp.hdepth = fp.calls.len
	return old, od, true
}

fn native_site_leave(env &MatchEnv, old CallSite, od int, ok bool) {
	if !ok {
		return
	}
	mut fp := unsafe { env.frame_pool }
	fp.hsite = old
	fp.hdepth = od
}

// native_strict_exit is the atexit hook native_fall arms: the program's
// output flushed, the falls named, exit status 3
fn native_strict_exit() {
	C.fflush(unsafe { nil })
	g_native_falls_mu.lock()
	n := g_native_falls.len
	mut b := strings.new_builder(256)
	for i, f in g_native_falls {
		if i > 0 && native_strict != 'list' {
			b.write_string('cx-native: … and ${n - 1} more (CX_NATIVE_STRICT=list names every one)\n')
			break
		}
		b.write_string('cx-native: fell back at ${f.what}: ${f.why}\n')
	}
	g_native_falls_mu.unlock()
	if n > 0 {
		eprint(b.str())
		C.fflush(unsafe { nil })
		C._exit(3)
	}
}

// native_tr writes one trace line in one write: [par] workers trace at once,
// and eprintln's line and newline written apart interleave
fn native_tr(s string) {
	// a build the exit drain waits for writes no trace: the program's last
	// answer is out, and a line after it would join it (cx-private#2089)
	if native_exiting() {
		return
	}
	eprint(s + '\n')
}

// a def turns native after this many compiled runs answered. The training
// run of `cx build --native` (CX_NATIVE_EMIT) and the executable it links
// (native_aot) sign a def at its first call: the entry definition runs once
// (n-body's main holds the 500,000-step loop; it was never signed, so the
// loop ran on the walker and converted the bodies into and out of a native
// advance at every step — cx-private#1934), and what the image links is what
// that one run's shapes make.
const native_train = native_emit_dir != ''
const native_hot_runs = if native_aot {
	u64(0)
} else if native_train {
	// the training run signs a def at its first call's answer instead
	// (native_train_sign): every def that call made run has a noted answer
	// by then, and the image carries those answers as seeds (cxn_aot_seeds)
	// for OUT, whose generation at the first call reads them — n-body's main
	// generated at its first call typed offset's answer opaque (offset had
	// not run), and advance over it went through the evaluator at every step
	u64(1)
} else if native_sync {
	u64(2)
} else {
	u64(64)
}

// native_heat_at_force (cx-core-code#368 C1): a run whose tier signs a def at
// its first calls — the training run, the linked executable, CX_NATIVE=sync,
// CX_NATIVE_STRICT — builds a lazy module def's compiled form at force, not at
// the heat line (module_def_heat)
const native_heat_at_force = native_aot || native_train || native_sync || native_strict_on

// g_native_gen_live counts the unit generations running (native_gen_q,
// native_par_worker_src). While one runs, a lazy module def's compiled form is
// built at its first read, not at the heat line (module_def_heat): the
// generator reads a callee's compiled form to inline or call it, and a warm
// run signs a def with a cached shape at its first call — its callees still
// under the line refused the unit (`call_d flips: compiled=false`), the cached
// shape was forgotten and the run built units its cold run had not
// (native_nest_callee_first_test)
__global g_native_gen_live = u64(0)

fn native_gen_live() bool {
	return C.atomic_load_u64(voidptr(&g_native_gen_live)) != 0
}

// native_aot: this executable was linked by `cx build --native` (its table
// answers key 0 with a marker): a def turns native after two runs, and on the
// calling thread, since its function is already in the image
// (the C call sits in a function of this module: a const initialised by a C
// call is emitted into the consumer's C unit under -usecache, which never sees
// cx_native_aot.c -- reader-parity and test-vcx-suite RED in cx-private's gate)
const native_aot = native_aot_linked()

// native_impure_compiles: an impure def (a command, or a def with [effects])
// is compiled only where native code may run it — a built executable or the
// training run of `cx build --native` (cx-private#2047; run_compiled_impure
// answers none anywhere else, and the walker runs the body). Under `cx run`
// its compiled tree was made for nothing: the connector walk's impure defs
// read 0.24 G instructions of native on's gap against CX_NATIVE=0
// (https://github.com/cx-home/cx-core-code/issues/371).
const native_impure_compiles = !native_off && (native_aot || native_train)

fn native_aot_linked() bool {
	return C.cxn_aot_lookup(0) != unsafe { nil }
}

// a call's working memory (records and collections it builds) is capped: a
// run past it answers BAIL and the whole call runs again on the compiled
// tree, whose values go as they die. The cap is a quarter of the box's memory,
// never under the floor (cx-private#2081: reverse-complement's main holds the
// game's 254 MB input and its answer in one call and bailed at the fixed
// 256 MB the training never reached; the walker's re-run then peaked at
// 1,930 MB — more than the native run the cap refused, and 13x Go's time)
const native_arena_cap_floor = i64(256 * 1024 * 1024)

// g_native_arena_cap: the cap once read (0: not yet); a race writes the same
// value twice
__global g_native_arena_cap = i64(0)

// native_arena_cap_bytes answers the cap: a quarter of the box's memory
// (cxn_phys_bytes), or the floor where the system does not say or holds less
fn native_arena_cap_bytes() i64 {
	if g_native_arena_cap == 0 {
		q := C.cxn_phys_bytes() / 4
		g_native_arena_cap = if q > native_arena_cap_floor { q } else { native_arena_cap_floor }
	}
	return g_native_arena_cap
}

enum NK {
	never
	i64_
	f64_
	bool_
	rec
	arr
	// str: a string, as its length and bytes (cxs); tup: a fixed-length
	// sequence of scalars and strings that do not share one shape (a
	// `(0.27e0, 'a')` row), read only — cx-private#1836
	str
	tup
	// opq: a record field the function never reads (fasta's fold state
	// {acc: null, seed: …} — its acc is the caller's): carried by the
	// record it sits in, answered back as the very node it was given
	opq
	// tree: an array whose every item is a tree, the empty array included —
	// the one recursive shape (cx-private#1963: binary-trees' nodes, `[]` and
	// `[$left, $right]`); its C value is a cxa whose items are trees
	tree
}

// NTy is a native shape. A collection is an array or a sequence (`array`):
// the array verbs take only the first, and a collection the function builds
// takes its comprehension's form.
@[heap]
struct NTy {
	k     NK
	keys  []string
	fts   []&NTy
	elem  &NTy = unsafe { nil }
	array bool
	// mark: the element name a collection the function builds takes
	// ('' a comprehension's sequence, seq_marker_name a `(…)` literal's,
	// arr_marker_name an array's) — not part of the shape's identity
	mark string
	// errv: an opaque value that is an err (cx-private#1963: an err a
	// `::err` parameter receives) — its own shape (key 'e'): native code
	// returns it, binds it and reads its steps, and passes it to nothing
	errv bool
	// merr (with errv): an opaque value that MAY be an err — the answer of a
	// host site inside a place the walker holds as an item (NGen.hold,
	// cx-core-code#304): an err there is kept as the item, as the walker
	// keeps it, and the run goes on. Its own shape (key 'm'): held places
	// (a [?for]'s yield and binding step, an item of a `(…)` / `[…]`
	// literal, a value of a record literal) take it; native code passes it
	// to nothing else (native_no_errv), a step of it reads its err on
	merr bool
	// num: an opaque value that is a number the native kinds do not hold —
	// a bigint, or an int beside one (cx-private#2046 item I: pi-digits'
	// [cast … :bigint] spigot). Arithmetic over it is the evaluator's own and
	// its answer stays opaque; not part of the shape's identity
	num bool
	// atom: an opaque value that is the keyword ATOM (its scalar's text),
	// known where it is generated — a keyword literal, or [$kind-of V] of a
	// value of a native shape (cx-private#2047: the cx pivots queries'
	// cb-cell); not part of the shape's identity
	atom string
	// bconst: a bool known where it is generated (1 false, 2 true) — = / !=
	// of two known keywords; an [?if] over it generates its taken branch
	// only. Not part of the shape's identity
	bconst u8
	// osrc: an opaque value's known source — 'csvrows': the answer of
	// [$csv:rows HANDLE] (cx-stdlib/csv's rows over a handle alone: the
	// iterator of its records, every cell a string); 'csvrow': one of those
	// records, the item of a [?for] over it (gen_for's host-iterated loop,
	// cx-core-code#270: the cx pivots kernels' load). Not part of the
	// shape's identity
	osrc string
	// olst: an opaque value that is a list the interpreter made — an
	// .fcomp node's [?to-array] answer (cx-private#2047: the cx pivots
	// queries' answer, which their cb-ck checksum folds): a fold over it
	// walks its items through the 'oseq' site, each opaque. Not part of the
	// shape's identity
	olst bool
}

// nty_merr is the shape of an opaque value that may be an err (NTy.merr)
fn nty_merr() &NTy {
	return &NTy{
		k:    .opq
		errv: true
		merr: true
	}
}

// nty_num is the shape of an opaque number (NTy.num)
fn nty_num() &NTy {
	return &NTy{
		k:   .opq
		num: true
	}
}

fn nty(k NK) &NTy {
	return &NTy{
		k: k
	}
}

fn (t &NTy) key() string {
	return match t.k {
		.never {
			'n'
		}
		.i64_ {
			'i'
		}
		.f64_ {
			'f'
		}
		.bool_ {
			'b'
		}
		.rec {
			mut s := 'r{'
			for i, k in t.keys {
				s += '${k.len}:${k}=${t.fts[i].key()};'
			}
			s + '}'
		}
		.arr {
			pre := if t.array { 'A[' } else { 'S[' }
			pre + t.elem.key() + ']'
		}
		.str {
			's'
		}
		.opq {
			if t.merr {
				'm'
			} else if t.errv {
				'e'
			} else {
				'o'
			}
		}
		.tree {
			'R'
		}
		.tup {
			mut s := 'T('
			for ft in t.fts {
				s += ft.key() + ';'
			}
			s + ')'
		}
	}
}

// ptr: the shape's C value is a pointer (into the call's arena, or a given
// value's)
fn (t &NTy) ptr() bool {
	return t.k == .rec || t.k == .arr || t.k == .str || t.k == .tup || t.k == .tree
}

fn (t &NTy) scalar() bool {
	return t.k == .i64_ || t.k == .f64_ || t.k == .bool_
}

fn (t &NTy) suffix() string {
	return match t.k {
		.i64_, .opq { 'i' }
		.f64_ { 'f' }
		.bool_ { 'b' }
		.never { 'n' }
		else { 'p' }
	}
}

fn ty_eq(a &NTy, b &NTy) bool {
	return a.key() == b.key()
}

// ctype is the C type of a value of shape t.
fn ctype(t &NTy) string {
	return match t.k {
		.i64_ { 'int64_t' }
		.f64_ { 'double' }
		.rec, .tup { 'uint64_t*' }
		.arr, .tree { 'cxa*' }
		.str { 'cxs*' }
		.opq { 'uint64_t' }
		else { 'int' }
	}
}

// dec reads an 8-byte slot expression as a value of shape t; enc the reverse.
fn dec(e string, t &NTy) string {
	return match t.k {
		.i64_ { '((int64_t)(${e}))' }
		.f64_ { 'cxn_f(${e})' }
		.bool_ { '((${e}) != 0)' }
		.rec, .tup { '((uint64_t*)(uintptr_t)(${e}))' }
		.arr, .tree { '((cxa*)(uintptr_t)(${e}))' }
		.str { '((cxs*)(uintptr_t)(${e}))' }
		.opq { '((uint64_t)(${e}))' }
		.never { '0' }
	}
}

fn enc(e string, t &NTy) string {
	return match t.k {
		.i64_ { '((uint64_t)(${e}))' }
		.f64_ { 'cxn_u(${e})' }
		.bool_ { '((uint64_t)((${e}) != 0))' }
		.rec, .arr, .str, .tup, .tree { '((uint64_t)(uintptr_t)(${e}))' }
		.opq { '((uint64_t)(${e}))' }
		.never { '0' }
	}
}

// NativeCtx is the C function's third argument: the signal flag the loops
// poll, the evaluator's own math functions, and the call's arena with its
// mark and release (a self call whose answer holds no pointer gives back
// what it built: cx-core-code#145).
struct NativeCtx {
	sig     voidptr
	pow_    voidptr
	sqrt_   voidptr
	alloc   voidptr
	arena   voidptr
	mark    voidptr
	release voidptr
	// fmtf: a float's text as the evaluator writes it (cx_format_float) into
	// the call's arena, a cxs (cx-private#1967: a [?str] float hole) — last, so
	// a function generated before it reads the fields it knew at their places
	fmtf voidptr
	// hcall / hctx: a call the generated code hands back to the evaluator — a
	// pure def of a declared answer the native subset does not take (the re
	// verbs over a regex or a match, cx-private#1968): native_host_call
	hcall voidptr
	hctx  voidptr
	// par: native_par_run — a [par] map generated as a native parallel loop
	// (gen_par_native) hands its worker function and its count here, and the
	// workers run on threads, each with its own arena (cx-private#1934)
	par voidptr
	// parw: native_par_worker — a [par] map site's worker, generated at the
	// map's first run above the bound (RULED (a2), cx-private#1934)
	parw voidptr
	// asy / asyw: native_async_spawn / native_async_join — a future whose
	// body runs on a thread of its own, joined at its [?await]
	// (cx-private#2046 family C piece 5); nil keeps the future in place
	asy  voidptr
	asyw voidptr
	// depth: the run's self-call depth (an int in the calling frame): the
	// generated code's cxn_depth, bounded at 256, past which a self call
	// answers BAIL — a frame counter, not a thread-local, since tcc has
	// none on macOS (cx-private#2050)
	depth voidptr
}

// NHost is one host call site: the def's name and the scope that binds it, the
// argument shapes and the declared answer's shape.
struct NHost {
	// gpass: an effect site ('eff', 'bfn', 'fcomp'), which lifts the guards
	// itself, or a forget site ('gdrop'), which evaluates nothing —
	// native_host_call_g passes it straight to native_host_call_x (set once
	// per unit, native_hosts_gpass)
	gpass bool
	// kleave: an operator's answer beside an opaque operand read in its
	// native operand's int kind — an answer of another kind (a float) leaves
	// the run; beside an effect call the unit is refused and generated once
	// more with that answer read opaque (cx-private#2047: TPC-H q22's mean)
	kleave bool
	name string
	ds   &Scope = unsafe { nil }
	// jname: a 'jfat' site's find-all-text def (name is the join's): the
	// compiled tree's fused join over find-all-text (native_jfat_host)
	jname string
	tys  []&NTy
	rt   &NTy = unsafe { nil }
	// a builtin (invoke_builtin, the compiled tree's call_b) or an operator
	// (eval_operator_element, the compiled tree's compiled_operator) the
	// evaluator answers in place of a def (cx-private#1972, #1973)
	bname string
	op    string
	// own: an operator (+ - *) or an idiv over opaque numbers (bigints) —
	// per operand, whether its value is a fresh arithmetic answer no name
	// holds (compiled_owns on the site's kids): the owned limb lane
	// (compiled_big_op_owned / compiled_big_idiv) builds the answer in that
	// operand's own buffer, as the compiled tree does for pi-digits' spigot
	// (cx-private#2052: every bigint operator in native code was
	// eval_operator_element's fresh allocation, slower than the walker)
	own []bool
	// kind: 'const' — the literal value knode (a scalar outside the native
	// kinds: null, a keyword …); 'wlit' — eval_literal of kast[0] per call (the
	// compiled tree's wlit); 'seq' / 'arr' — a `(…)` / `[…]` literal of the
	// argument values (items of mixed shapes) — each answered opaque
	// (cx-private#1975); 'pgive' — a [?let]-bound collection a later 'eff'
	// site takes, converted once at its binding and given (native_host_pgive,
	// NGen.pgs; https://github.com/cx-home/cx-platform-store/issues/99)
	kind  string
	knode cx.Node
	kast  []cx.ProgramNode
	// klet: kind 'fcomp' — the name a [?let] binds the comprehension to and the let's later
	// clauses and body (CN.klet; cx-core-code#309, fcomp_eval_keep), one pointer
	klet &FjLet = unsafe { nil }
	// skinds: kind 'seq' / 'arr' — the literal's item kinds ('splice' a
	// [?splice] item, whose value's members it adopts; cx-private#2046 item G)
	skinds []string
	// steps: kind 'path' — apply_value_path's steps over the one argument
	// (an opaque value's attribute, child or member read; cx-private#1976)
	steps []cx.ProgramPathStep
	// kind 'cn': a compiled-tree node the native subset has no arm for, run
	// by the compiled tree itself (cx-private#2000) — the node, the def it
	// belongs to, the slots it reads (the arguments' first part, in order)
	// and the free names it reads (the rest, read as a capture)
	cn     &CN          = unsafe { nil }
	cd     &CompiledDef = unsafe { nil }
	cslots []int
	cfree  []string
	// clz: a 'cn' site of an inlined callee's node, taken from the unit's
	// record with no node named — filled at its first ask from the unit
	// generated again (native_cn_lazy_fill, cx-core-code#268); nil once filled
	// and for a generated unit
	clz &NParLazy = unsafe { nil }
	// bpack: the def is bytes:pack (its body the bytes-pack builtin's call)
	// over a string and a native sequence of ints — packed straight from the
	// sequence when the format's fields are all integer fields
	// (native_bytes_pack, cx-examples#249)
	bpack bool
	// perr: the site is the held value's own call (NGen.hnode) and takes an
	// argument that may be an err (NTy.merr) as it is: an err there is the
	// site's answer, as the walker's call of an err is the err, and the call is
	// not made (cx-core-code#304)
	perr bool
	// kind 'eff' (cx-private#2047, the design §1): an effect call — NAME an
	// impure native the walker's entry answers (dispatch_call_fallback, a
	// call_e's), or, when DS is set, an impure def it binds (the walker's own
	// call of it, compiled_call_closure) — made at the site's position (LINE,
	// COL, FILE: the call's span, as exec_call_e makes it current)
	line int
	col  int
	file int
	// pre: the site was generated before the unit's first effect call, in
	// the unit's own tree (not an inlined callee's) and inside no loop —
	// every run reaches it before any effect acts, so a bail there hands the
	// unit back to the walker with nothing acted (cx-private#2055 does not
	// refuse it; cx-private#1934: binary-trees' top-level form reads
	// [$str:to-int …] through the evaluator before io:write-file)
	pre bool
	// rd: an 'eff' site that only reads the process's state (native_eff_reads:
	// [$env:argv], an impure def whose body is [$env-argv]) — it acts nothing,
	// so it is not counted in NGen.neff and a run that bails after it hands
	// the unit back to the walker as before any effect (hctx.acted unchanged)
	rd bool
	// keep: the held value's own call whose answer has a scalar shape, the
	// yield of a comprehension [$count …] reads (NGen.keepn,
	// https://github.com/cx-home/cx-core-code/issues/305) — an err it answers
	// is the item, as the walker holds it: it goes on the call's side err
	// list (NHostCtx.serr), the item takes the shape's zero value and the run
	// goes on. [$count] reads the items' number only, so the err is never read
	keep bool
	// drop: the arguments (by position) that are a text an earlier host site
	// answered and native code reads only here (NGen.fresh) — once this call
	// has read them, their given nodes are forgotten (native_host_call), so
	// the call's given map stops holding them
	// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement's
	// replace -> reverse -> translate chain held every step's text of a section)
	drop []int
	// kskip: a keep site below the held value (NGen.kspine, cx-core-code#305
	// piece 3) — the walker's call of an err is the err, so the yield is the
	// err: the generated code jumps past the rest of the yield and never reads
	// the site's answer (native_keep_err puts no zero value)
	kskip bool
	// nores: an 'eff' site whose answer is bound to a [?let] name nothing reads
	// (gen_let: no later binding and not the body) and has a collection's
	// shape — the answer is not converted, native code takes the empty
	// collection (native_host_eff_answer); an err it answers is the run's as
	// before (https://github.com/cx-home/cx-platform-store/issues/99: put-docs
	// answers its 10,000 hashes a call, read by no bulk load)
	nores bool
	// chit / cmiss: an 'eff' site's resolved def (native_site_closure: the
	// compiled tree's CCallHit and its rule), kept while the tables it was read
	// from stand; cmiss counts the records the site made (crun_chit_cap)
mut:
	chit  &CCallHit = unsafe { nil }
	cmiss u8
}

// native_site_closure is scope_closure_ptr(h.ds, h.name) for an 'eff' site of
// a def, kept on the site as call_d_resolve keeps a compiled call site's
// (CCallHit: the same record, the same rule — the defining scope and, for a
// module member, the alias's module scope, each at the write count and
// closure-table size the pointer was read at). Every call of the site asked
// the defining scope's table, the alias table, the module's def head and the
// module scope's table again
// (https://github.com/cx-home/cx-private/issues/2052: fasta 25M's 4.17
// million written lines, 43 of a write site's 281 samples on box-2).
fn native_site_closure(h &NHost) &Closure {
	ds := h.ds
	if isnil(ds) {
		return unsafe { nil }
	}
	ch := unsafe { &CCallHit(C.atomic_load_ptr(voidptr(&h.chit))) }
	if !isnil(ch) && voidptr(ch.ds) == voidptr(ds) && ch.gen == ds.gen && ch.clen == ds.closures.len
		&& (isnil(ch.ms) || (ch.mgen == ch.ms.gen && ch.mclen == ch.ms.closures.len)) {
		return ch.clp
	}
	if h.cmiss >= crun_chit_cap {
		return scope_closure_ptr(ds, h.name)
	}
	// each table's write count and size read BEFORE the resolution: a write
	// landing after them makes the record stale, never a stale record valid
	gen := ds.gen
	clen := ds.closures.len
	mut ms := unsafe { &Scope(nil) }
	if h.name !in ds.closures {
		// a module member: the alias's module scope holds it
		idx := h.name.index(':') or { return scope_closure_ptr(ds, h.name) }
		a := scope_alias_of(ds, h.name[..idx]) or { return scope_closure_ptr(ds, h.name) }
		ms = a.scope
		if isnil(ms) {
			return scope_closure_ptr(ds, h.name)
		}
	}
	mgen := if isnil(ms) { u64(0) } else { ms.gen }
	mclen := if isnil(ms) { 0 } else { ms.closures.len }
	clp := scope_closure_ptr(ds, h.name)
	if isnil(clp) {
		return clp
	}
	rec := &CCallHit{
		ds:    ds
		gen:   gen
		clen:  clen
		ms:    ms
		mgen:  mgen
		mclen: mclen
		clp:   clp
	}
	unsafe {
		mut m := &NHost(h)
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

// NHostCtx is ctx->hctx: the call's conversions, its host sites, the evaluating
// env the call came from.
struct NHostCtx {
mut:
	// impure: the run is an impure def's (native_try_x): its 'wlit' hosts
	// open the walker hole guard (native_wlit_guarded)
	impure bool
	ni    &NIn    = unsafe { nil }
	hosts []NHost = unsafe { native_no_hosts }
	// psites: the unit's [par] map sites (ctx->parw's ids)
	psites []&NParSite = unsafe { native_no_psites }
	env    &MatchEnv   = unsafe { nil }
	// why: under CX_NATIVE_TRACE, the host site that answered 1 (the bail
	// trace names it)
	why string
	// acted: the 'eff' sites that acted in this run (cx-private#2047) — a
	// run that bails after one is never run again from its start (Q1 (a));
	// eret / has_eret: the err an 'eff' site answered where native code takes
	// no err, the run's answer (the design §1, errors case (ii))
	acted    int
	eret     cx.Node
	has_eret bool
	// eat: the 'eff' site the run bailed after (its id), for the refusal
	eat int = -1
	// serr: the side err list — the errs a keep site answered (NHost.keep,
	// cx-core-code#305), each the item it stands for, in the order they came;
	// sidx: each one's item index in its comprehension (the 'skeep' site sets
	// it, -1 until then), read by the consumers' 'sfind' sites (piece 2)
	// (https://github.com/cx-home/cx-core-code/issues/395: each list starts as the
	// shared empty one, as NIn's do: a list with no default is an empty array
	// literal, one heap block at every native call; an append copies it out first)
	serr []cx.Node = unsafe { native_no_nodes }
	sidx []i64     = unsafe { native_no_i64s }
}

// native_keep_err: site H answered the err RES where it keeps it (NHost.keep):
// RES goes on the side err list and OUT takes the zero value of H's scalar
// shape, the run goes on — 2, so the generated code records the item's index
// beside it (gen_host_vals' 'skeep' site, cx-core-code#305 piece 2); 1 when H
// keeps no err or the zero does not convert
fn native_keep_err(mut hc NHostCtx, h NHost, res cx.Node, out &u64) int {
	if !h.keep || isnil(h.rt) {
		return 1
	}
	if h.kskip {
		hc.serr << res
		hc.sidx << -1
		unsafe {
			*out = 0
		}
		return 2
	}
	z := match h.rt.k {
		.i64_ { cx.mk_int(0) }
		.f64_ { cx.mk_float(0.0) }
		.bool_ { cx.mk_bool(false) }
		.str { cx.mk_string('') }
		else { return 1 }
	}
	v := hc.ni.to_native(z, h.rt) or { return 1 }
	hc.serr << res
	hc.sidx << -1
	unsafe {
		*out = v
	}
	return 2
}

// NKept: a kept comprehension's C variables (gen_for, cx-core-code#305
// piece 2) — n the errs its keep sites kept, f the item index of the first,
// b that err's position on the side err list, a the output collection
struct NKept {
	ok bool
	n  string
	f  string
	b  string
	a  string
}

// native_side_err answers the side err list's sites (cx-core-code#305 piece
// 2), each over ints: 'skeep' (I) — the err the keep site just put is item I
// of its comprehension, answers its position; 'sfind' (B, N, I) — the
// position among the N errs from position B whose item is I, or -1; 'sget'
// (P) — the err at position P, the item the walker holds (an opaque value
// that may be an err); 'sret' (P) — the err at P is the run's answer (errors
// case (ii)), the run ends
fn native_side_err(mut hc NHostCtx, h NHost, args &u64, n i64, out &u64) int {
	a := unsafe { [i64(args[0]), if n > 1 { i64(args[1]) } else { 0 }, if n > 2 { i64(args[2]) } else { 0 }] }
	match h.kind {
		'skeep' {
			if hc.sidx.len == 0 {
				return 1
			}
			hc.sidx[hc.sidx.len - 1] = a[0]
			unsafe {
				*out = u64(hc.sidx.len - 1)
			}
			return 0
		}
		'sfind' {
			mut p := i64(-1)
			if a[0] >= 0 && a[1] > 0 && a[0] + a[1] <= i64(hc.sidx.len) {
				for j in int(a[0]) .. int(a[0] + a[1]) {
					if hc.sidx[j] == a[2] {
						p = i64(j)
						break
					}
				}
			}
			unsafe {
				*out = u64(p)
			}
			return 0
		}
		'sget', 'sret' {
			if a[0] < 0 || a[0] >= i64(hc.serr.len) {
				return 1
			}
			e := hc.serr[int(a[0])]
			if h.kind == 'sret' {
				hc.eret = e
				hc.has_eret = true
				return 1
			}
			v := hc.ni.to_native(e, h.rt) or { return 1 }
			unsafe {
				*out = v
			}
			return 0
		}
		else {
			return 1
		}
	}
}

// native_host_call is ctx->hcall: site ID's def called through the evaluator
// (compiled_call_closure, the compiled tree's own call of a def), its arguments
// read back from their native shapes, its answer written into the declared
// shape. 1 — the call leaves for the compiled tree — when the site, the def or
// the env is missing, the call raises or answers an err or an absence, or the
// answer does not take the declared shape.
fn native_host_call(hp voidptr, id i64, args &u64, n i64, out &u64) int {
	// the call runs inside a native extent: the def-entry kernel stays out
	// (kernel_entry_env_ok, https://github.com/cx-home/cx-core-code/issues/342)
	C.cx_native_ext_enter()
	rc := native_host_call_g(hp, id, args, n, out)
	C.cx_native_ext_leave()
	if rc == 0 {
		mut hc := unsafe { &NHostCtx(hp) }
		if !isnil(hc) && id >= 0 && id < i64(hc.hosts.len) && hc.hosts[int(id)].drop.len > 0
			&& !isnil(hc.ni) && !isnil(hc.ni.gv) {
			for i in hc.hosts[int(id)].drop {
				if i64(i) < n {
					native_given_forget(mut hc.ni.gv, unsafe { args[i] })
					if native_trace {
						native_tr('cx-native: given dropped at host ${id}')
					}
				}
			}
		}
	}
	if rc == 1 && (native_trace || native_strict_on) {
		mut hc := unsafe { &NHostCtx(hp) }
		if !isnil(hc) && id >= 0 && id < i64(hc.hosts.len) {
			h := hc.hosts[int(id)]
			hc.why = ' at host ${id} (${h.kind} ${h.name}${h.bname}${h.op})'
		}
	}
	return rc
}

// NativeParFn is a native parallel loop's worker (gen_par_native's cxn_pwK):
// the call's ctx, the loop's slots and answer array, the items [lo, hi)
type NativeParFn = fn (voidptr, voidptr, i64, i64) int

// native_par_run is ctx->par: worker WF over N items split evenly among the
// [par] default width's threads (the evaluator's par_map width), each thread
// with its own arena and a copy of the caller's ctx; 0 when every worker
// answered, 1 when one did not (the caller then runs the evaluator's par_map).
// A worker whose share holds host sites (native_par_worker_src: NParSite.whosts)
// gets a host ctx of its own (native effects design §2, family C): a cloned
// env over the caller's (as par_map clones per worker: its own frame over the
// bindings, its own closures table, the shared ProgramState), its own NIn, the
// spawner's capabilities, and par_worker_begin/end around the share.
//
// The pool (https://github.com/cx-home/cx-private/issues/2119 S2): the
// workers are threads kept between calls (g_npool_*, started on the first
// call that needs them, never more than the widest call's W in all) and they
// claim the items in small chunks from a shared counter (NParClaim) instead of
// an even share each: a program making 2,000 [par] calls started W threads
// per call, and an even split waits for its slowest share (a slow core, or
// one costly item). A call that finds the pool held (a [par] started inside a
// worker, or by another thread at the same time) runs as before, on threads
// of its own with an even split: it never waits on a pool its caller holds.
// CX_NATIVE_PAR_POOL=0 is the off arm (every call as before).
fn native_par_run(cp voidptr, n i64, wf voidptr, env voidptr) int {
	if n <= 0 {
		return 1
	}
	mut w := i64(resolve_par_width(0, false) or { 1 })
	if w > n {
		w = n
	}
	ps := native_par_site_of(wf)
	if !isnil(ps) && ps.opq && !native_par_bytes_on {
		// CX_NATIVE_PAR_BYTES=0: a built worker of an opaque-item site is not
		// run; the caller's serial native loop answers
		return 1
	}
	if native_trace {
		native_tr('cx-native: native [par] loop, ${n} items on ${w} workers')
	}
	if !isnil(ps) && ps.whosts.len > 0 {
		p := unsafe { &NativeCtx(cp) }
		mut hc := unsafe { &NHostCtx(p.hctx) }
		if isnil(hc) || isnil(hc.env) {
			return 1
		}
		pe := hc.env
		hw := &NParHost{
			ps:       unsafe { ps }
			opqs:     if isnil(hc.ni) { []cx.Node{} } else { native_pk_shared(hc.ni) }
			state:    pe.state
			binds:    pe.bind_snapshot()
			closures: pe.closures
			scope:    scope_copy_for_spawn(pe.scope, pe.state)
			carry:    cap_thread_carry()
			sink:     if ps.opq && !ps.weff && native_par_sink_on() {
				new_par_sink(n, w)
			} else {
				unsafe { &NParSink(nil) }
			}
		}
		if native_trace {
			native_tr('cx-native: native [par] loop with ${ps.whosts.len} host site(s) per worker')
		}
		mut outs := []&NParOut{cap: int(w)}
		for _ in 0 .. w {
			outs << &NParOut{}
		}
		mut hj := &NParJob{
			st:   pe.state
			cp:   cp
			wf:   wf
			env:  env
			cl:   native_par_claim_host(n, w, native_par_host_chunk_div)
			rs:   []int{len: int(w), init: 1}
			hw:   hw
			outs: outs
		}
		mut hrs := []int{}
		gh := if ps.opq { native_par_gc_hold() } else { GcTriggerHold{} }
		if native_trace && gh.held > 0 {
			native_tr('cx-native: [par] collector held: trigger ${gh.old / 1024} -> ${gh.held / 1024} KB while the workers run')
		}
		ga := if gh.held > 0 { gc_total_allocated() } else { u64(0) }
		defer {
			native_par_gc_release(gh, ga)
		}
		if native_par_pool_run(mut hj, int(w)) {
			hrs = hj.rs.clone()
		} else {
			mut hths := []thread int{cap: int(w)}
			for k in 0 .. w {
				native_par_thread_started(false)
				hths << spawn native_par_part_h(cp, wf, env, n * k / w, n * (k + 1) / w,
					hw, outs[k])
			}
			hrs = hths.wait()
		}
		tj := if native_par_times { i64(time.sys_mono_now()) } else { i64(0) }
		mut rc := native_par_settle(mut hc, hrs, outs)
		if ps.opq && (rc != 0 || !native_par_bytes_on || isnil(hc.ni) || ps.weff
			|| !native_par_join_opqs(mut hc.ni, env, n, hw.opqs.len, outs)) {
			// no effect site in such a share (native_par_worker_src): a share
			// not taken leaves the map to the caller's serial native loop
			rc = 1
		}
		// the call's end: the trigger held for the image goes back (F1 condition (4),
		// https://github.com/cx-home/cx-private/issues/2119)
		par_sink_release(hw.sink)
		mut ars := []&NArena{cap: outs.len}
		for o in outs {
			ars << &o.ar
		}
		native_par_keep(cp, ars, rc == 0 && ps.ptr)
		if native_par_times {
			eprintln('cx-native: [par] times us: settle + join + keep ${(i64(time.sys_mono_now()) - tj) / 1000}')
		}
		if rc == 0 && ps.ptr && !isnil(hc.ni) {
			// the workers' free-name copies the answers may point into stay
			// held until the caller's call ends (its native_free_release)
			for o in outs {
				hc.ni.cg << o.cg
			}
		} else {
			for o in outs {
				for c in o.cg {
					mut e := unsafe { c }
					e.busy--
				}
			}
		}
		return rc
	}
	if !isnil(ps) && ps.opq {
		// an opaque answer is made by a host call of the share: a worker
		// with none is not one of these (native_par_worker_src)
		return 1
	}
	keep := !isnil(ps) && ps.ptr
	mut ars := []&NArena{cap: int(w)}
	for _ in 0 .. w {
		ars << &NArena{}
	}
	if w <= 1 {
		rc := native_par_part(cp, wf, env, 0, n, if keep { ars[0] } else { unsafe { &NArena(nil) } })
		native_par_keep(cp, ars, rc == 0 && keep)
		return rc
	}
	// a worker's answer goes to its slot here (native_par_part_to): a thread
	// whose function answers a value has the answer's box made on the
	// collector's heap by the worker's own thread
	mut pj := &NParJob{
		st:   native_ctx_state(cp)
		cp:   cp
		wf:   wf
		env:  env
		cl:   native_par_claim(n, w, native_par_chunk_div)
		keep: keep
		ars:  ars
		rs:   []int{len: int(w), init: 1}
	}
	if native_par_pool_run(mut pj, int(w)) {
		mut prc := 0
		for r in pj.rs {
			if r != 0 {
				prc = 1
			}
		}
		native_par_keep(cp, ars, prc == 0 && keep)
		return prc
	}
	mut rs := []int{len: int(w), init: 1}
	mut ths := []thread{cap: int(w)}
	for k in 0 .. w {
		native_par_thread_started(false)
		ths << spawn native_par_part_to(cp, wf, env, n * k / w, n * (k + 1) / w, if keep {
			ars[k]
		} else {
			unsafe { &NArena(nil) }
		}, unsafe { &rs[k] })
	}
	ths.wait()
	mut rc := 0
	for r in rs {
		if r != 0 {
			rc = 1
		}
	}
	native_par_keep(cp, ars, rc == 0 && keep)
	return rc
}

// native_par_gchold_mb: CX_NATIVE_PAR_GCHOLD — the collector's trigger is held
// this many MB above the live heap while a [par] bytes call's workers run
// (https://github.com/cx-home/cx-private/issues/2119 S8; default 48, 0 the arm
// before). A collection stops every thread: mandelbrot's rows in one call at
// 2,000 took one inside the call with its 12-20 workers stopped 0.33-0.64 ms
// (box-p / box-2 VGC_GCTRACE=2), at 16,000 six (the first 3.6 ms); the
// process-wide VGC_NEXT_GC_MB=16 read 2,000 10.35 vs 11.03 ms (p25, box-p).
// G1: 48, not 16 — the 16,000-row call's rows are 32 MB, and a 16 MB hold let
// one collection start inside it (box-p, the bar program: 2 collections in the
// run held 16, 1 held 48 or 64, 3 at 0); the hold only defers the call's own
// garbage, and the bar program's rows are live, so the peak does not move
// (VGC_NEXT_GC_MB=48 45.7 MB = the default's, d2119/split1.rc).
const native_par_gchold_mb = native_par_env_int0('CX_NATIVE_PAR_GCHOLD', 48)

// native_par_env_int0 is native_par_env_int where 0 is a value (off)
fn native_par_env_int0(name string, dflt i64) i64 {
	v := os.getenv(name)
	if v == '' || v.i64() < 0 {
		return dflt
	}
	return v.i64()
}

// native_par_gc_hold floors the collector's trigger at the live heap plus
// native_par_gchold_mb before a [par] call's workers run: no collection starts
// inside the call until it has allocated that much. A trigger already higher
// is left. V's gc_hold_trigger_mb (vlib/builtin/allocation.c.v): moved with a
// compare-and-swap, a collection's trigger update (under its stop) wins.
fn native_par_gc_hold() GcTriggerHold {
	return gc_hold_trigger_mb(int(native_par_gchold_mb))
}

// native_par_gchold_charge_on: CX_NATIVE_PAR_GCHOLD_CHARGE=0 is the arm
// before — the hold's release forgave the call's allocation (V's
// gc_release_trigger: the live heap now plus the headroom the trigger had
// before the hold). Right for a program's one call; over many calls every
// call's bytes were forgiven, the trigger rose with them and the collector
// all but stopped: 63 calls of 256 mandelbrot rows at 16,000, each row written
// and dead at once, peaked 43-46 MB with 8 collections against 14-16 MB and
// 133 with CX_NATIVE_PAR_GCHOLD=0 and 17 MB / 200 on the build before the
// hold (box-2, W=28; https://github.com/cx-home/cx-private/issues/2119).
const native_par_gchold_charge_on = os.getenv('CX_NATIVE_PAR_GCHOLD_CHARGE') != '0'

// native_par_gc_release gives the trigger back at the call's end and charges
// the call: with no collection since the hold the trigger becomes the higher
// of the trigger before the hold and the live heap now — the hold moves a
// collection from inside the call to its end, it forgives nothing. A0 is
// gc_total_allocated() at the hold: the call's bytes, up to the headroom the
// trigger had, are taken off that headroom (V's gc_release_trigger adds the
// headroom of the hold it is handed to the live heap now).
fn native_par_gc_release(h GcTriggerHold, a0 u64) {
	if h.held == 0 || !native_par_gchold_charge_on {
		gc_release_trigger(h)
		return
	}
	head := if h.old > h.live { h.old - h.live } else { u64(0) }
	a1 := gc_total_allocated()
	burst := if a1 > a0 { a1 - a0 } else { u64(0) }
	spent := if burst < head { burst } else { head }
	gc_release_trigger(GcTriggerHold{
		cycle: h.cycle
		old:   h.old
		held:  h.held
		live:  h.live + spent
	})
}

// native_par_pool_on: CX_NATIVE_PAR_POOL=0 starts a [par] loop's threads at
// every call and splits its items evenly up front (the arm before
// https://github.com/cx-home/cx-private/issues/2119 S2)
const native_par_pool_on = os.getenv('CX_NATIVE_PAR_POOL') != '0'

// cx-private#2119 C1: [$pow B E] over two ints whose base is a literal power
// of two is a shift in the generated C (CX_NATIVE_POW_SHIFT=0: the
// square-and-multiply loop, the arm before)
const native_pow_shift_on = os.getenv('CX_NATIVE_POW_SHIFT') != '0'

// native_pow_shift_log2: M when the C operand S is the int literal 2^M
// ('((int64_t)8LL)' -> 3), M in 1..62; else 0
fn native_pow_shift_log2(s string) int {
	pre := '((int64_t)'
	if !s.starts_with(pre) || !s.ends_with('LL)') {
		return 0
	}
	digits := s[pre.len..s.len - 3]
	if digits.len == 0 || digits.len > 19 {
		return 0
	}
	for c in digits {
		if c < `0` || c > `9` {
			return 0
		}
	}
	v := digits.u64()
	if v < 2 || v & (v - 1) != 0 {
		return 0
	}
	mut m := 0
	mut x := v
	for x > 1 {
		x >>= 1
		m++
	}
	return if m <= 62 { m } else { 0 }
}

// native_par_park_free: a kept thread gives its arena chunk cache back to the
// system when its share of a job ends, before it says it is done
// (https://github.com/cx-home/cx-private/issues/2119 P1, 'parked, it holds
// nothing'). A worker's arena gives its standard chunks to its thread's cache
// (cx_native_chunks.c, up to two of 64 KB) and only the thread's exit unmapped
// them, so with the kept threads every parked worker held one chunk (2,000
// mandelbrot rows) or two (16,000) under the caller's concat: the ORIGINAL
// program peaked 8.80 MB against 7.55 with CX_NATIVE_PAR_POOL=0 and 44.6
// against 42.2-42.7 (box-p read3.rc, 18 workers). CX_NATIVE_PAR_PARK_FREE=0 is
// the arm before; =1 unmaps the chunks; =2 keeps them mapped and gives their
// pages back (madvise), so the thread's next job maps nothing.
const native_par_park_free = native_par_park_free_mode()

fn native_par_park_free_mode() int {
	return match os.getenv('CX_NATIVE_PAR_PARK_FREE') {
		'0' { 0 }
		'2' { 2 }
		else { 1 }
	}
}

// native_par_pool_detach: CX_NATIVE_PAR_POOL_DETACH=0 keeps a parked kept thread
// registered with the collector (native_par_pool_thread)
const native_par_pool_detach = os.getenv('CX_NATIVE_PAR_POOL_DETACH') != '0'

// NParClaim: a [par] loop's items handed out in chunks of CHUNK from the shared
// counter NEXT (an atomic add each); a worker takes chunks until the counter
// passes N
@[heap]
struct NParClaim {
mut:
	next  u64
	n     i64
	chunk i64
	// guided (CX_NATIVE_PAR_TAIL, a host-path call): a claim takes the smaller
	// of chunk and the items left over 2*w, at least one — the last claims are
	// single items (native_par_claim_host)
	guided bool
	w      i64
}

// native_par_tail_on: CX_NATIVE_PAR_TAIL=0 hands a host-path [par] call's items
// out in equal chunks to the end (the arm before
// https://github.com/cx-home/cx-private/issues/2119 T1); on, the chunks shrink
// with the items left, so the call does not end on one slow core's last chunk
// (mandelbrot at 16,000 in one call: workers ended ~7 ms apart, the last on
// an efficiency core, box-p)
const native_par_tail_on = os.getenv('CX_NATIVE_PAR_TAIL') != '0'

// native_par_claim_host is native_par_claim for a call whose workers make host
// calls, guided when native_par_tail_on
fn native_par_claim_host(n i64, w i64, div i64) &NParClaim {
	mut c := native_par_claim(n, w, div)
	c.guided = native_par_tail_on
	c.w = if w < 1 { 1 } else { w }
	return c
}

// native_par_claim: N items for W workers in chunks of an even share over DIV
// (at least one item): small enough that a slow core or a costly item holds
// only its own chunk, large enough that the counter is not every item's on a
// long numeric map
// CX_NATIVE_PAR_CHUNK_DIV: the chunk is an even share over this (default 8; 1 — one
// share-sized chunk a worker, still claimed). CX_NATIVE_PAR_HOST_CHUNK_DIV: the
// same for a worker whose share makes host calls (default 8 too). Half a share
// there read 2 MB less at 16,000 when each worker call's arena went to the
// join (276 vs 59.9 MB before an opaque-item site stopped being ptr), and
// after it the slower wall: the card port's 256 rows a call 1.75-1.79 s at
// half a share against 1.62-1.72 at an eighth, 16-17 vs 18-19 MB (box-1,
// cells box-1-pp2119p3d / p3e; RULED design-private2119d 00:13 ET 12-05)
const native_par_chunk_div = native_par_env_int('CX_NATIVE_PAR_CHUNK_DIV', 8)
const native_par_host_chunk_div = native_par_env_int('CX_NATIVE_PAR_HOST_CHUNK_DIV', 8)

fn native_par_env_int(name string, dflt i64) i64 {
	v := os.getenv(name)
	if v == '' || v.i64() < 1 {
		return dflt
	}
	return v.i64()
}

fn native_par_claim(n i64, w i64, div i64) &NParClaim {
	mut c := n / (w * div)
	if c < 1 {
		c = 1
	}
	return &NParClaim{
		n:     n
		chunk: c
	}
}

// take: the next chunk [lo, hi), or lo >= hi when the items are all handed out
fn (mut c NParClaim) take() (i64, i64) {
	if c.guided {
		for {
			mut cur := C.atomic_load_u64(&c.next)
			if i64(cur) >= c.n {
				return c.n, c.n
			}
			mut ch := (c.n - i64(cur)) / (2 * c.w)
			if ch > c.chunk {
				ch = c.chunk
			}
			if ch < 1 {
				ch = 1
			}
			if C.atomic_compare_exchange_strong_u64(&c.next, &cur, cur + u64(ch)) {
				return i64(cur), i64(cur) + ch
			}
		}
	}
	lo := i64(C.atomic_fetch_add_u64(&c.next, u64(c.chunk)))
	if lo >= c.n {
		return c.n, c.n
	}
	hi := if lo + c.chunk > c.n { c.n } else { lo + c.chunk }
	return lo, hi
}

// NParJob: one [par] call as the pool's threads run it — worker K writes its
// answer to RS[K]; HW / OUTS when the call's workers make host calls
// (native_par_part_hc), else ARS[K] is worker K's kept arena when KEEP
@[heap]
struct NParJob {
mut:
	// st: the program state of the call that runs the job (nil when its
	// context holds no env) — native_par_pool_spawn runs its pending const
	// passes before a thread starts (cx-core-code#453)
	st   &ProgramState = unsafe { nil }
	cp   voidptr
	wf   voidptr
	env  voidptr
	cl   &NParClaim = unsafe { nil }
	keep bool
	ars  []&NArena
	rs   []int
	hw   &NParHost = unsafe { nil }
	outs []&NParOut
	// fan (https://github.com/cx-home/cx-private/issues/2119 S6): the job's
	// threads are started on demand (native_par_pool_run_fan) — PENDING counts
	// the workers woken for it that have not answered (the last one posts
	// g_npool_done once), MISS the workers it found with no thread (the caller
	// starts MISS[0]; the thread started for MISS[r] starts MISS[2r+1] and
	// MISS[2r+2] while items are still unclaimed), POS[k] worker k's place in
	// MISS (-1: its thread was kept from an earlier call)
	fan     bool
	pending u64
	miss    []int
	pos     []int
	// t0 / ts / te: CX_NATIVE_PAR_TIMES=1 — the job's start and each worker's
	// first and last moment on it (time.sys_mono_now ns; 0: never woken)
	t0 i64
	ts []i64
	te []i64
	// pf: the arena chunks the job's kept threads gave back to the system as
	// they parked (native_par_park_free)
	pf u64
	// ending: the job's threads end with it and the caller joins them
	// (native_par_keep_from: the pool keeps its threads from a later call on)
	ending bool
}

// native_par_times: CX_NATIVE_PAR_TIMES=1 prints a [par] call's phases on the
// kept threads in microseconds (https://github.com/cx-home/cx-private/issues/2119
// S6): from the call's start to its first and last worker's start, the first
// and last worker's end, the join, and the call's end
const native_par_times = os.getenv('CX_NATIVE_PAR_TIMES') == '1'

fn native_par_times_line(j &NParJob, w int, tdone i64) {
	mut s0 := i64(-1)
	mut s1 := i64(-1)
	mut e0 := i64(-1)
	mut e1 := i64(-1)
	mut ran := 0
	for k in 0 .. w {
		if j.ts[k] == 0 {
			continue
		}
		ran++
		a := (j.ts[k] - j.t0) / 1000
		b := (j.te[k] - j.t0) / 1000
		if s0 < 0 || a < s0 {
			s0 = a
		}
		if a > s1 {
			s1 = a
		}
		if e0 < 0 || b < e0 {
			e0 = b
		}
		if b > e1 {
			e1 = b
		}
	}
	eprintln('cx-native: [par] times us: ${ran} of ${w} workers ran; started ${s0}..${s1}, ended ${e0}..${e1}, caller back ${(tdone - j.t0) / 1000}')
}

// g_npool_*: the kept [par] threads. g_npool_mu is held by the caller whose job
// the pool runs (a try: a caller that finds it held starts threads of its own);
// thread K waits on g_npool_go[K], runs g_npool_job's worker K, posts
// g_npool_done. g_native_par_started counts the threads [par] loops started
// (the trace's 'cx-native: [par] thread started' lines)
__global (
	g_npool_mu           = sync.new_mutex()
	g_npool_go           []&sync.Semaphore
	g_npool_done         = sync.new_semaphore()
	g_npool_job          voidptr
	g_native_par_started u64
	g_npool_up           []bool
	// g_npool_calls: the [par] calls the pool has run; g_npool_th (under
	// g_npool_th_mu): the threads of a job whose threads end with it, for the
	// caller's join (native_par_keep_from)
	g_npool_calls u64
	g_npool_th    []thread
	g_npool_th_mu = sync.new_mutex()
)

// native_par_keep_from: the pool keeps its threads from the process's Nth
// [par] call on (https://github.com/cx-home/cx-private/issues/2119 P1c;
// CX_NATIVE_PAR_KEEP_FROM, default 2; 1 = every call's threads are kept, the
// arm before). A parked thread holds its stack's top page (its waiting frames)
// whatever it gives back: 18 threads x 16 KB = 0.28 MB under the caller's
// join of a program that makes ONE [par] call and never uses them again — the
// ORIGINAL mandelbrot program at 2,000 rows read 7.66 MB against 7.24 with
// CX_NATIVE_PAR_POOL=0 after the chunk cache was gone (box-p split1.log). So
// the threads of the calls before the Nth end with their call, as
// CX_NATIVE_PAR_POOL=0's do, and the caller joins them before it goes on (the
// stacks are unmapped when it joins the answers); a program that makes many
// calls starts its W threads once more at call N and runs on kept threads
// from there.
const native_par_keep_from = native_par_keep_from_n()

fn native_par_keep_from_n() u64 {
	v := os.getenv('CX_NATIVE_PAR_KEEP_FROM')
	return if v == '' || v.int() < 1 { u64(2) } else { u64(v.int()) }
}

// native_ctx_state — the program state of the host call native context CP runs
// under; nil when it holds none (a worker's own context: no host, no scope)
fn native_ctx_state(cp voidptr) &ProgramState {
	if isnil(cp) {
		return unsafe { nil }
	}
	p := unsafe { &NativeCtx(cp) }
	if isnil(p.hctx) {
		return unsafe { nil }
	}
	hc := unsafe { &NHostCtx(p.hctx) }
	if isnil(hc.env) {
		return unsafe { nil }
	}
	return hc.env.state
}

// native_par_pool_spawn starts kept thread K on its semaphore S; ENDING (its
// job's threads end with it): the handle is kept for the caller's join
fn native_par_pool_spawn(k int, s &sync.Semaphore, ending bool, st &ProgramState) {
	// a pool thread can call back into the host and read a module scope:
	// no const pass of the job's state ST may still be pending (REVIEW-378
	// (2) R1; cx-core-code#453). A kept thread that later runs a host job of
	// another state: that job's scope_copy_for_spawn ran its state's passes.
	lazy_before_thread_start(st)
	if !ending {
		spawn native_par_pool_thread(k, s)
		return
	}
	t := spawn native_par_pool_thread(k, s)
	g_npool_th_mu.lock()
	g_npool_th << t
	g_npool_th_mu.unlock()
}

// native_par_pool_join waits for the threads of a job that ended with it
// (each left its loop after it answered) and answers how many
fn native_par_pool_join() int {
	g_npool_th_mu.lock()
	ths := g_npool_th.clone()
	g_npool_th.clear()
	g_npool_th_mu.unlock()
	ths.wait()
	return ths.len
}

// native_par_fan_on: CX_NATIVE_PAR_FANOUT=0 starts every missing kept thread on
// the caller before the job runs (the arm before
// https://github.com/cx-home/cx-private/issues/2119 S6); on, the caller starts
// one and the threads it fans out to start the rest, each only while the
// job's items are not all claimed (native_par_pool_run_fan)
const native_par_fan_on = os.getenv('CX_NATIVE_PAR_FANOUT') != '0'

// native_par_thread_started counts a thread a [par] loop starts (POOL: one
// kept for later calls) and says so under CX_NATIVE_TRACE=1
fn native_par_thread_started(pool bool) {
	native_par_thread_started_by(pool, -1)
}

// native_par_thread_started_by: BY the kept thread that started it (worker
// BY's), -1 the caller
fn native_par_thread_started_by(pool bool, by int) {
	t := C.atomic_fetch_add_u64(&g_native_par_started, u64(1)) + 1
	if native_trace {
		who := if by < 0 { 'the caller' } else { 'kept thread ${by}' }
		native_tr('cx-native: [par] thread started (${if pool { 'kept' } else { 'this call' }}, ${t} in all, by ${who})')
	}
}

// native_par_pool_run runs job J's W workers on the kept threads and answers
// true when they have all answered; false — nothing ran — when the pool is
// off or held (the caller then starts threads of its own)
fn native_par_pool_run(mut j NParJob, w int) bool {
	if !native_par_pool_on || w < 1 || !g_npool_mu.try_lock() {
		return false
	}
	if native_par_times {
		j.ts = []i64{len: w}
		j.te = []i64{len: w}
		j.t0 = i64(time.sys_mono_now())
	}
	g_npool_calls++
	j.ending = g_npool_calls < native_par_keep_from
	if native_par_fan_on {
		native_par_pool_run_fan(mut j, w)
		if native_par_times {
			native_par_times_line(j, w, i64(time.sys_mono_now()))
		}
		return true
	}
	for g_npool_go.len < w {
		s := sync.new_semaphore()
		k := g_npool_go.len
		g_npool_go << s
		native_par_thread_started(true)
		native_par_pool_spawn(k, s, j.ending, j.st)
	}
	g_npool_job = voidptr(j)
	for k in 0 .. w {
		mut s := g_npool_go[k]
		s.post()
	}
	for _ in 0 .. w {
		g_npool_done.wait()
	}
	mut ended := 0
	if j.ending {
		// every thread of the pool was started for this job: none is left
		ended = native_par_pool_join()
		g_npool_go.clear()
	}
	if native_par_times {
		native_par_times_line(j, w, i64(time.sys_mono_now()))
	}
	g_npool_job = unsafe { nil }
	g_npool_mu.unlock()
	if native_trace {
		native_tr('cx-native: [par] loop on the kept threads, chunks of ${j.cl.chunk}; parked, the threads gave back ${j.pf} arena chunks${native_par_ended_note(j.ending, ended)}')
	}
	return true
}

// native_par_pool_run_fan is native_par_pool_run (the pool's lock held) with
// the threads started on demand (https://github.com/cx-home/cx-private/issues/2119
// S6). A pthread start and, at the process's exit, a parked thread's teardown
// cost 10-25 us each: the caller starting W threads one after another before
// the first item ran put ~0.5 ms on a run whose [par] map had 8 or 64 small
// rows (mandelbrot at N 8 / 64 / 500, box-p split3 + box-2 p4a reads). Here the
// kept threads are woken as before (a post each); of the workers with no
// thread the caller starts the first, and each thread started for the job
// starts its two in MISS's tree before it claims — only while items are left
// unclaimed, so a map of a few cheap items starts few threads, and a long one
// has its W in log2 W rounds of starts on the threads, not W on the caller.
// A worker never woken answered nothing: its slot reads 0 and its out no span.
fn native_par_pool_run_fan(mut j NParJob, w int) {
	for g_npool_go.len < w {
		g_npool_go << sync.new_semaphore()
		g_npool_up << false
	}
	j.fan = true
	j.pos = []int{len: w, init: -1}
	for k in 0 .. w {
		j.rs[k] = 0
		if !g_npool_up[k] {
			j.pos[k] = j.miss.len
			j.miss << k
		}
	}
	mut woke := u64(0)
	for k in 0 .. w {
		if g_npool_up[k] {
			woke++
		}
	}
	if j.miss.len > 0 {
		woke++
	}
	j.pending = woke
	g_npool_job = voidptr(j)
	for k in 0 .. w {
		if g_npool_up[k] {
			mut s := g_npool_go[k]
			s.post()
		}
	}
	if j.miss.len > 0 {
		native_par_fan_start(j.miss[0], -1, j.ending, j.st)
	}
	g_npool_done.wait()
	mut ended := 0
	if j.ending {
		// a job whose threads end with it found none kept (the calls before
		// it ended theirs too): every thread up was started for it
		ended = native_par_pool_join()
		for k in 0 .. g_npool_up.len {
			g_npool_up[k] = false
		}
	}
	g_npool_job = unsafe { nil }
	g_npool_mu.unlock()
	if native_trace {
		native_tr('cx-native: [par] loop on the kept threads, chunks of ${j.cl.chunk}, ${j.miss.len} started on demand of ${w}; parked, the threads gave back ${j.pf} arena chunks${native_par_ended_note(j.ending, ended)}')
	}
}

// native_par_fan_start starts worker K's kept thread (BY: the worker whose
// thread starts it, -1 the caller) with its go already posted
fn native_par_fan_start(k int, by int, ending bool, st &ProgramState) {
	g_npool_up[k] = true
	mut s := g_npool_go[k]
	s.post()
	native_par_thread_started_by(true, by)
	// ST's passes ran at the caller's first start (BY -1), on one thread
	native_par_pool_spawn(k, s, ending, st)
}

// native_par_ended_note: the end of a kept-threads call's trace line when its
// threads ended with it
fn native_par_ended_note(ending bool, ended int) string {
	return if ending {
		'; its ${ended} threads ended (the pool keeps them from call ${native_par_keep_from})'
	} else {
		''
	}
}

// native_par_fan_out: worker K, its thread just started for job J, starts its
// two in J's MISS tree while J's items are not all claimed (each counted in
// J.pending before K answers, so the job cannot end before they do)
fn native_par_fan_out(mut j NParJob, k int) {
	r := j.pos[k]
	if r < 0 {
		return
	}
	for c in [2 * r + 1, 2 * r + 2] {
		if c >= j.miss.len {
			return
		}
		if i64(C.atomic_load_u64(&j.cl.next)) >= j.cl.n {
			return
		}
		C.atomic_fetch_add_u64(&j.pending, u64(1))
		native_par_fan_start(j.miss[c], k, j.ending, j.st)
	}
}

fn C.vgc_thread_attach() int
fn C.vgc_thread_detach()

// native_par_pool_thread is kept thread K: it waits for a job, runs its worker
// K over the chunks it claims, says it is done, and waits again. Parked, it is
// not the collector's (vgc_thread_detach, as a thread's exit does: its
// allocation is counted and its cached spans go back), and it registers again
// when a job wakes it (vgc_thread_attach) — a registered parked thread held up
// to a megabyte of allocation the pacer had not seen: mandelbrot's card port
// built --native, 8 rows a call at 2,000, ran 3 collections with the kept
// threads against 24 with threads started per call, and peaked 8.9 against
// 6.0 MB (box-1, cell box-1-pp2119p3f). Parked, it holds nothing of the
// collector's: the semaphore is g_npool_go's, the job the caller's. Nor of
// the native arena's: its thread's chunk cache goes back to the system before
// it says it is done (native_par_park_free), so the pages are gone when the
// caller joins the answers.
fn native_par_pool_thread(k int, s &sync.Semaphore) {
	mut go_ := unsafe { s }
	for {
		$if vgc ? {
			if native_par_pool_detach {
				C.vgc_thread_detach()
			}
		}
		go_.wait()
		$if vgc ? {
			if native_par_pool_detach {
				C.vgc_thread_attach()
			}
		}
		mut j := unsafe { &NParJob(g_npool_job) }
		if j.ts.len > k {
			j.ts[k] = i64(time.sys_mono_now())
		}
		if j.fan {
			native_par_fan_out(mut j, k)
		}
		if !isnil(j.hw) {
			j.rs[k] = native_par_part_hc(j.cp, j.wf, j.env, 0, 0, j.hw, j.outs[k], j.cl)
		} else {
			j.rs[k] = native_par_part_c(j.cp, j.wf, j.env, 0, 0, if j.keep {
				j.ars[k]
			} else {
				unsafe { &NArena(nil) }
			}, j.cl)
		}
		if j.te.len > k {
			j.te[k] = i64(time.sys_mono_now())
		}
		if native_par_park_free != 0 {
			gone := C.cxn_chunks_flush(native_par_park_free)
			if gone > 0 {
				C.atomic_fetch_add_u64(&j.pf, u64(gone))
			}
		}
		// read before the answer: the job is the caller's again after it
		ending := j.ending
		if !j.fan || C.atomic_fetch_sub_u64(&j.pending, u64(1)) == 1 {
			g_npool_done.post()
		}
		if ending {
			// the pool does not keep this call's threads
			// (native_par_keep_from): the caller joins this one
			return
		}
	}
}

// native_par_keep: the workers' kept arenas (a [par] map answering
// collections, strings or records: its answers point into them) — adopted by
// the caller's arena when every worker answered (OK), else given back
fn native_par_keep(cp voidptr, ars []&NArena, ok bool) {
	p := unsafe { &NativeCtx(cp) }
	for a in ars {
		mut w := unsafe { a }
		if ok && !isnil(p.arena) {
			mut ca := unsafe { &NArena(p.arena) }
			native_arena_adopt(mut ca, mut w)
		} else {
			w.free_all()
		}
	}
}

// native_par_join_opqs takes a [par] map's opaque answers into the caller's
// opaque list NI at the join, on the caller's thread
// (https://github.com/cx-home/cx-private/issues/2119): worker K ran the items
// [N*K/W, N*(K+1)/W) over a copy of the caller's list (its first BASE values)
// and wrote each answer as an index in its own list. The values each worker
// made (its list past BASE) are appended to NI in worker order, and each
// answer past BASE is moved by its worker's offset; an answer under BASE is
// the caller's own value at the same index. False — the caller then runs the
// serial native loop — when a worker's list is shorter than BASE (it trimmed
// the caller's values) or an answer lies past its list.
fn native_par_join_opqs(mut ni NIn, env voidptr, n i64, base int, outs []&NParOut) bool {
	if isnil(env) || ni.opqs.len != base {
		return false
	}
	ep := unsafe { &u64(env) }
	oa := unsafe { &u64(voidptr(ep[0])) }
	if isnil(oa) || i64(unsafe { oa[0] }) != n {
		return false
	}
	d := unsafe { &u64(voidptr(oa[1])) }
	for o in outs {
		// a worker the pool never woke (native_par_pool_run_fan) ran no
		// item and holds no list: it adds nothing
		if o.opqs.len < base && !(o.spans.len == 0 && o.opqs.len == 0) {
			return false
		}
	}
	// each worker's answers are the items it ran: its spans (a kept thread's
	// claimed chunks, else its one even share), and together they cover [0, n)
	mut covered := i64(0)
	for o in outs {
		for q := 0; q + 1 < o.spans.len; q += 2 {
			if o.spans[q] < 0 || o.spans[q + 1] > n {
				return false
			}
			covered += o.spans[q + 1] - o.spans[q]
			for i in o.spans[q] .. o.spans[q + 1] {
				v := unsafe { d[i] }
				if native_sink_tagged(v) {
					// a row written in place, answered as a handle by the worker's loop:
					// it names one of the worker's sinks
					// (and the caller has a number left for it: sink_id)
					if int((v >> 32) & 0x3fffffff) >= o.sinks.len
						|| ni.sinks_n() + o.sinks.len >= 0x3fffffff {
						return false
					}
					continue
				}
				if v >= u64(o.opqs.len) {
					return false
				}
			}
		}
	}
	if covered != n {
		return false
	}
	// F1b (https://github.com/cx-home/cx-private/issues/2119): a worker whose values are all rows
	// of its call's sink — each the view of a slot of the image — joins as HANDLES: no value of
	// it joins the caller's list (0.39 MB of nodes at 16,000 rows), each answer becomes the
	// handle of its row's slot under the caller's number of the sink. Any other worker's values
	// join the list as before, in one block of their size.
	// ns0: the caller's sinks before this join (those it takes in get their place in the list)
	ns0 := ni.sinks_n()
	mut hsid := []int{len: outs.len, init: -1}
	// wcells: the values the workers' lists hold past the caller's (the trace line's count)
	mut wcells := i64(0)
	for o in outs {
		if o.opqs.len > base {
			wcells += i64(o.opqs.len - base)
		}
	}
	if native_par_sink_on() {
		mut add := 0
		for k in 0 .. outs.len {
			o := outs[k]
			mut all := o.sinks.len > 0 && o.opqs.len > base
			if all {
				for j in base .. o.opqs.len {
					if par_sink_slot_of(o.sinks[0], o.opqs[j]) < 0 {
						all = false
						break
					}
				}
			}
			if all {
				hsid[k] = ni.sink_id(o.sinks[0])
			}
			if hsid[k] < 0 {
				add += o.opqs.len - base
			}
		}
		if add > 0 && ni.opqs.cap < ni.opqs.len + add {
			mut nl := []cx.Node{cap: ni.opqs.len + add}
			nl << ni.opqs
			ni.opqs = unsafe { nl }
		}
	}
	for k in 0 .. outs.len {
		mut o := outs[k]
		off := u64(ni.opqs.len - base)
		// wm: the caller's number of each of the worker's sinks (-1: not yet taken in)
		mut wm := []int{len: o.sinks.len, init: -1}
		for q := 0; q + 1 < o.spans.len; q += 2 {
			for i in o.spans[q] .. o.spans[q + 1] {
				v := unsafe { d[i] }
				if native_sink_tagged(v) {
					// the worker's handle: no value joins the list — it is re-labelled
					// with the caller's number of the sink
					ws := int((v >> 32) & 0x3fffffff)
					if wm[ws] < 0 {
						wm[ws] = ni.sink_id(o.sinks[ws])
					}
					unsafe {
						d[i] = native_sink_handle(wm[ws], i64(v & 0xffffffff))
					}
					continue
				}
				if v >= u64(base) {
					unsafe {
						d[i] = if hsid[k] >= 0 {
							native_sink_handle(hsid[k], par_sink_slot_of(o.sinks[0], o.opqs[int(v)]))
						} else {
							v + off
						}
					}
				}
			}
		}
		if o.spans.len == 0 && o.opqs.len == 0 {
			continue
		}
		if hsid[k] < 0 {
			for j in base .. o.opqs.len {
				ni.opqs << o.opqs[j]
			}
		}
		o.opqs = []cx.Node{}
	}
	joined := ni.opqs.len - base
	if ni.sinks_n() > ns0 {
		// the sinks taken in live as long as the list's values made here do: ONE value of
		// the list stands for them (NParSink.jbase), and a trim of the list back past it —
		// a round's end, an impure def's release — lets them go (NIn.sinks_drop). Without
		// it a program of many [par] calls in one native run held every call's image
		// (run.cx at 16,000: 63 images of 512 KB, 44 MB against 14)
		ph := ni.opqs.len
		ni.opqs << cx.mk_null()
		for i in ns0 .. ni.sinks_n() {
			mut s := ni.sink_at(i)
			s.jbase = ph
		}
	}
	if native_trace {
		mut tagged := i64(0)
		for i in 0 .. n {
			if native_sink_tagged(unsafe { d[i] }) {
				tagged++
			}
		}
		native_tr('cx-native: [par] map: ${n} opaque answers taken at the join (${tagged} as sink handles, ${joined} values joined the list, ${wcells} values in the workers\' lists)')
	}
	return true
}

// native_arena_adopt moves W's chunks into A (piece 3 of family C): they are
// appended after A's own, so a release to a mark taken before gives them back
// with everything after the mark; A's bump then starts a new chunk (left 0),
// so whatever A allocates next lies past them — a mark taken after this (its
// chunk count includes them) releases only what follows. W's spare chunks go
// back; W is left empty.
fn native_arena_adopt(mut a NArena, mut w NArena) {
	n := w.nchunks()
	for i in 0 .. n {
		c := if i == 0 { w.first } else { w.chunks[i - 1] }
		if a.first == 0 && a.chunks.len == 0 {
			a.first = c
		} else {
			a.chunks << c
		}
	}
	if n > 0 {
		a.total += w.total
		if a.total > a.peak {
			a.peak = a.total
		}
		a.left = 0
	}
	w.first = 0
	w.chunks.clear()
	w.total = 0
	w.cur = unsafe { nil }
	w.left = 0
	w.free_all()
}

// native_par_part_to is a worker thread's entry: native_par_part's answer
// written to OUT, the caller's slot for this worker
fn native_par_part_to(cp voidptr, wf voidptr, env voidptr, lo i64, hi i64, keep &NArena, out &int) {
	rc := native_par_part(cp, wf, env, lo, hi, keep)
	unsafe {
		*out = rc
	}
}

// native_par_part runs one worker over [lo, hi) in an arena of its own, given
// back whole when it returns (its answers are scalars, already written into
// the caller's array); a host call is not the worker's to make
fn native_par_part(cp voidptr, wf voidptr, env voidptr, lo i64, hi i64, keep &NArena) int {
	return native_par_part_c(cp, wf, env, lo, hi, keep, unsafe { nil })
}

// native_par_part_c is native_par_part over [lo, hi), or — CL not nil, a kept
// thread's share — over the chunks it claims from CL until they are all
// handed out or one does not answer
fn native_par_part_c(cp voidptr, wf voidptr, env voidptr, lo i64, hi i64, keep &NArena, cl &NParClaim) int {
	// the arena's lists start as the shared empty ones (as a run's own
	// arena's, native_no_u64s): a fresh empty list is a block on the
	// collector's heap, and the worker's thread made two of them here — a
	// thread's first blocks there are pages of its own
	mut a := NArena{
		step:   native_worker_step
		chunks: unsafe { native_no_u64s }
		spare:  unsafe { native_no_ptrs }
	}
	mut depth := 0
	p := unsafe { &NativeCtx(cp) }
	c := NativeCtx{
		sig:     p.sig
		pow_:    p.pow_
		sqrt_:   p.sqrt_
		alloc:   p.alloc
		arena:   unsafe { voidptr(&a) }
		mark:    p.mark
		release: p.release
		fmtf:    p.fmtf
		hcall:   voidptr(native_par_no_host)
		hctx:    unsafe { nil }
		par:     p.par
		depth:   unsafe { voidptr(&depth) }
	}
	f := NativeParFn(wf)
	rc, took := native_par_items(f, voidptr(&c), env, lo, hi, cl)
	if native_trace {
		if !isnil(cl) {
			native_tr('cx-native: [par] worker took ${took} items')
		}
		native_arena_reach(mut a)
		native_tr('cx-native: [par] worker arena reached ${a.reach} B')
	}
	if rc == 0 && !isnil(keep) {
		// the answers point into this arena: the caller adopts it
		mut k := unsafe { keep }
		native_arena_adopt(mut k, mut a)
		return rc
	}
	a.free_all()
	return rc
}

// native_par_items runs worker F over [lo, hi) (CL nil) or over the chunks it
// claims from CL; its answer (0 when every chunk answered) and the items it ran
fn native_par_items(f NativeParFn, c voidptr, env voidptr, lo i64, hi i64, cl &NParClaim) (int, i64) {
	if isnil(cl) {
		return f(c, env, lo, hi), hi - lo
	}
	mut cm := unsafe { cl }
	mut took := i64(0)
	for {
		l, h := cm.take()
		if l >= h {
			break
		}
		took += h - l
		rc := f(c, env, l, h)
		if rc != 0 {
			return rc, took
		}
	}
	return 0, took
}

// NParHost: what a worker with host sites needs from its caller, read on the
// calling thread (native_par_run): the site, the caller env's state, bindings,
// closures and scope (cloned per worker, par_map's par_worker_env), and the
// spawner's capabilities. opqs: the caller's opaque values — an opaque value
// travels as its index in the list of the NIn that holds it, so a worker
// starts its own list as a copy of the caller's, and a caller's value the
// worker's code reads (regex-redux's text, a host answer main holds) is the
// very node (cx-private#2085: a worker that started empty read the regex it
// had just compiled in the text's place)
struct NParHost {
	ps       &NParSite     = unsafe { nil }
	opqs     []cx.Node
	state    &ProgramState = unsafe { nil }
	binds    map[string]cx.Node
	closures map[string]&Closure
	scope    &Scope = unsafe { nil }
	carry    CapCarry
	// sink: the call's image its workers write their bytes rows into (F1,
	// https://github.com/cx-home/cx-private/issues/2119; nil: CX_NATIVE_PAR_SINK=0, or not a
	// map of opaque items)
	sink &NParSink = unsafe { nil }
}

// NParOut: what a worker with host sites leaves its caller (native_par_settle):
// the effects that acted on its share, the err an effect answered, the error
// an effect call raised (MatchEnv.native_raise of its env), the effect it
// stopped after
@[heap]
struct NParOut {
mut:
	acted    int
	has_eret bool
	eret     cx.Node
	raise    voidptr
	at       string
	why      string
	// ar / cg: a worker of a map answering collections keeps its arena and
	// its free-name copies held for the caller (native_par_keep)
	ar NArena
	cg []&NFreeCache
	// opqs: a worker of a map answering opaque values leaves its opaque list
	// (the caller's copy it started from, then the values its share made)
	// for the join (native_par_join_opqs)
	opqs []cx.Node
	// sinks: the worker's sinks, by the number its sink handles carry (F1b: a row written in
	// place is answered as a handle, native_sink_tag; the join re-labels it with the caller's)
	sinks []&NParSink
	// spans: the items [lo, hi) the worker ran, in pairs (a kept thread's
	// claimed chunks, else its one share); flo: where its last chunk started
	// (the failing one when it did not answer)
	spans []i64
	flo   i64 = -1
}

// native_par_settle: the [par] loop's answer from its workers' (native effects
// design §2, family C). Every worker answered: 0, the effects that acted are
// the caller's (a later bail never runs them again). A worker did not and no
// effect acted on any share: 1, the caller's fallback runs the map. A worker
// did not after an effect acted: 2, the caller's run stops (it never runs the
// effects again, Q1 (a)) with the lowest-index failing share's outcome as the
// run's — the error its effect raised, the err its effect answered, else the
// refusal naming the effect (native_try_x) — par_map's 'lowest index wins'
fn native_par_settle(mut hc NHostCtx, rcs []int, outs []&NParOut) int {
	mut acted := 0
	mut fail := -1
	for k, rc in rcs {
		acted += outs[k].acted
		if !isnil(outs[k].raise) {
			acted++
		}
		// the lowest-index failing share: a kept thread's chunks are not in
		// worker order, so the one whose failing chunk starts first
		if rc != 0 && (fail < 0 || outs[k].flo < outs[fail].flo) {
			fail = k
		}
	}
	if fail < 0 {
		hc.acted += acted
		return 0
	}
	if acted == 0 {
		return 1
	}
	o := outs[fail]
	hc.acted += acted
	hc.eat = -1
	if !isnil(o.raise) {
		mut oenv := unsafe { &MatchEnv(hc.env) }
		if isnil(oenv.native_raise) {
			oenv.native_raise = o.raise
		}
	} else if o.has_eret && !hc.has_eret {
		hc.eret = o.eret
		hc.has_eret = true
	}
	at := if o.at != '' { ' after the effect call `${o.at}`' } else { '' }
	hc.why = ' in a [par] worker${at}${o.why}'
	if native_trace {
		native_tr('cx-native: native [par] loop stopped after an effect (worker ${fail})${hc.why}')
	}
	return 2
}

// native_par_part_h is native_par_part for a worker whose share makes host
// calls: its host ctx is its own (the site's worker host sites, a cloned env,
// its own NIn whose arena is the worker's), on a thread that adopted the
// spawner's capabilities and holds a par worker token as par_map's do
fn native_par_part_h(cp voidptr, wf voidptr, env voidptr, lo i64, hi i64, hw &NParHost, po &NParOut) int {
	return native_par_part_hc(cp, wf, env, lo, hi, hw, po, unsafe { nil })
}

// native_par_claim_free_on: CX_NATIVE_PAR_CLAIM_FREE=0 is the arm before — a
// host-path worker of an opaque-item map kept each claim's arena bytes to its
// end (https://github.com/cx-home/cx-private/issues/2119 P6). The worker
// function runs one claim [lo, hi): its loop builds the claim's answers and
// gives its steps back only once they pass native_compact_bytes (32 KB, a
// constant of the generated loop — NArena.step is a [?loop]'s), so a claim
// ended with up to 32 KB of them in the arena, and nothing gave them back
// before the next claim: the peak grew with the claims — mandelbrot's rows,
// 4,000 in one call on 18 workers, 13 MB at 8 claims a worker and 52 MB at 64
// (box-p); at 16,000 T1's guided tail (about 170 more claims) read +2.1 MB, and
// the kept threads' claims of core main (144) held their share at every size.
// An opaque-item map's answers are indices in the worker's opaque list
// (NParSite.opq), no word of its arena, and its share has no effect site
// (native_par_worker_src refuses one), so after each claim the arena goes
// back to where the worker started.
const native_par_claim_free_on = os.getenv('CX_NATIVE_PAR_CLAIM_FREE') != '0'

// native_par_part_hc is native_par_part_h over [lo, hi), or over the chunks it
// claims from CL (a kept thread's share); PO.spans lists the [lo, hi) it ran
fn native_par_part_hc(cp voidptr, wf voidptr, env voidptr, lo i64, hi i64, hw &NParHost, po &NParOut, cl &NParClaim) int {
	nd := caps_thread_adopt(hw.carry)
	par_worker_begin()
	defer {
		par_worker_end()
	}
	defer {
		caps_thread_unadopt()
	}
	defer {
		if nd {
			caps_thread_pop_net_denies([]string{})
		}
	}
	// the commands' [effects] narrowings over the site, over the adopted set
	// (an intersection: a caller already narrowed is narrowed again to the same)
	csaved := caps_tl_token()
	for nw in hw.ps.narrow {
		caps_push_effects_narrowed(nw.caps, nw.owner)
	}
	defer {
		if hw.ps.narrow.len > 0 {
			caps_restore(csaved)
		}
	}
	mut wenv := par_worker_env(hw.state, hw.binds, hw.closures, hw.scope)
	mut ni := NIn{
		arena: NArena{
			// native_par_item_step_on: this worker's rounds give back at the
			// worker step, as native_par_part_c's arena always did
			step:   if native_par_item_step_on { native_worker_step } else { native_compact_bytes }
			chunks: unsafe { native_no_u64s }
			spare:  unsafe { native_no_ptrs }
		}
		opqs:  if hw.opqs.len > 0 { hw.opqs.clone() } else { unsafe { native_no_nodes } }
		cg:    unsafe { native_no_caches }
	}
	mut hc := NHostCtx{
		ni:    unsafe { &ni }
		hosts: hw.ps.whosts
		env:   unsafe { &wenv }
	}
	ni.sink = hw.sink
	if !isnil(hw.sink) && hw.sink.w > 0 {
		// the call's sink is the worker's sink 0: a row written in place is answered by its
		// loop's 'opackh' site as a handle naming its slot (native_sink_tag), no value in
		// the worker's list — which so needs no room for a value a row (P7 list cut (a))
	}
	if hw.ps.weff {
		// an effect site's answers are given back with the arena's marks,
		// and the arena takes no cap, as an impure def's run's (cx-private#2047)
		ni.arena.opqs = unsafe { voidptr(&ni.opqs) }
		ni.arena.nocap = true
	}
	p := unsafe { &NativeCtx(cp) }
	mut depth := 0
	c := NativeCtx{
		sig:     p.sig
		pow_:    p.pow_
		sqrt_:   p.sqrt_
		alloc:   p.alloc
		arena:   unsafe { voidptr(&ni.arena) }
		mark:    p.mark
		release: p.release
		fmtf:    p.fmtf
		hcall:   voidptr(native_host_call)
		hctx:    unsafe { voidptr(&hc) }
		par:     p.par
		depth:   unsafe { voidptr(&depth) }
	}
	f := NativeParFn(wf)
	mut pm := unsafe { po }
	mut rc := 0
	if isnil(cl) {
		pm.spans = [lo, hi]
		pm.flo = lo
		ni.slo = lo
		ni.shi = hi
		ni.sk = 0
		rc = f(voidptr(&c), env, lo, hi)
	} else {
		mut cm := unsafe { cl }
		// the arena's start, where each claim's bytes go back to
		// (native_par_claim_free_on)
		back := native_par_claim_free_on && hw.ps.opq && !hw.ps.weff
		mut m0 := [5]i64{}
		if back {
			native_arena_mark(unsafe { voidptr(&ni.arena) }, &m0[0])
		}
		for {
			l, h := cm.take()
			if l >= h {
				break
			}
			pm.spans << l
			pm.spans << h
			pm.flo = l
			// the chunk's slots in the call's image (F1): its K-th row is item l + K
			ni.slo = l
			ni.shi = h
			ni.sk = 0
			rc = f(voidptr(&c), env, l, h)
			if rc != 0 {
				break
			}
			if back {
				native_arena_release(unsafe { voidptr(&ni.arena) }, &m0[0])
			}
		}
	}
	if rc != 0 && native_trace {
		native_tr('cx-native: native [par] worker [${pm.flo}, …) did not answer${hc.why}')
	}
	if native_trace {
		native_arena_reach(mut ni.arena)
		native_tr('cx-native: [par] worker arena reached ${ni.arena.reach} B')
	}
	pm.acted = hc.acted
	pm.has_eret = hc.has_eret
	pm.eret = hc.eret
	pm.raise = wenv.native_raise
	if hc.eat >= 0 && hc.eat < hc.hosts.len {
		pm.at = hc.hosts[hc.eat].name
	}
	pm.why = hc.why
	if rc == 0 && hw.ps.ptr {
		ni.arena.opqs = unsafe { nil }
		ni.arena.gv = unsafe { nil }
		native_arena_adopt(mut pm.ar, mut ni.arena)
		pm.cg = ni.cg.clone()
		return rc
	}
	if rc == 0 && hw.ps.opq {
		// the share's opaque answers: the values its host calls made, for the
		// caller's join (native_par_join_opqs); its arena goes back
		pm.opqs = ni.opqs
		pm.sinks = ni.sinks_all()
	}
	native_free_release(mut ni)
	ni.arena.free_all()
	return rc
}

// ── futures on threads (cx-private#2046 family C piece 5) ──────────────────
// A future the compiled tree admits (compiled_def.v async_admits: a pure body,
// a handle only awaited) whose body answers a scalar runs on a thread of its
// own (gen_async_thread): ctx->asy at its [?let], ctx->asyw at its first
// [?await]. Two such futures bound one after the other are in flight at once,
// as the walker's eager spawns are (async.v run_future_thread).
// CX_NATIVE_ASYNC_THREAD=0 keeps every future in place (piece 4).
const native_async_thread_on = os.getenv('CX_NATIVE_ASYNC_THREAD') != '0'

// NAsync is a future on a thread: the spawner's ctx fields, read on the
// spawning thread (the thread never reads the spawner's frame), the env's
// bytes copied (the answer word, then the slots the body reads), the thread.
// Allocated with malloc, as the env copy is: only the generated C holds it.
struct NAsync {
mut:
	c   NativeCtx
	env voidptr
	th  thread int
	// keep / ar (piece 6, futures beyond scalar): a body answering a
	// collection, string or record allocates its answer in AR, an arena of
	// the future's own that outlives its thread; the join adopts it into the
	// spawner's arena (native_arena_adopt, as a [par] worker's kept arena is)
	keep bool
	ar   &NArena = unsafe { nil }
	// nocap: the spawner's arena takes no cap (an impure def's run,
	// cx-private#2047 Q2 (a)) — nor does the future's: a body that runs in
	// place without a cap does not bail on its thread (row(3e7)'s 240 MB list)
	nocap bool
}

// g_native_async_n: the futures in flight (spawned, not yet joined)
__global g_native_async_mu = sync.new_mutex()
__global g_native_async_n = 0

// native_async_spawn is ctx->asy: worker WF (gen_async_thread's cxn_afK) run
// on a thread over a copy of the NBYTES at ENV; the handle, or nil when the
// future stays in place (the caller then computes the body itself). KEEP:
// the body's answer points into the arena it ran in (piece 6), which the
// join hands to the spawner's arena
fn native_async_spawn(cp voidptr, wf voidptr, env voidptr, nbytes i64, keep int) voidptr {
	if !native_async_thread_on || isnil(cp) || isnil(wf) || isnil(env) || nbytes < 8 {
		return unsafe { nil }
	}
	p := unsafe { &NativeCtx(cp) }
	if keep != 0 && isnil(p.arena) {
		return unsafe { nil }
	}
	mut h := unsafe { &NAsync(malloc(int(sizeof(NAsync)))) }
	if isnil(h) {
		return unsafe { nil }
	}
	unsafe {
		vmemset(h, 0, int(sizeof(NAsync)))
	}
	h.env = unsafe { malloc(int(nbytes)) }
	if isnil(h.env) {
		unsafe { free(h) }
		return unsafe { nil }
	}
	unsafe { vmemcpy(h.env, env, int(nbytes)) }
	if !isnil(p.arena) {
		h.nocap = unsafe { &NArena(p.arena) }.nocap
	}
	if keep != 0 {
		h.keep = true
		h.ar = &NArena{
			nocap: h.nocap
		}
	}
	h.c = NativeCtx{
		sig:     p.sig
		pow_:    p.pow_
		sqrt_:   p.sqrt_
		alloc:   p.alloc
		mark:    p.mark
		release: p.release
		fmtf:    p.fmtf
		hcall:   voidptr(native_par_no_host)
		hctx:    unsafe { nil }
		par:     p.par
	}
	g_native_async_mu.lock()
	g_native_async_n++
	k := g_native_async_n
	g_native_async_mu.unlock()
	if native_trace {
		native_tr('cx-native: future on a thread, ${k} in flight')
	}
	lazy_before_thread_start(native_ctx_state(cp)) // REVIEW-378 (2) R1, as at the pool spawn
	h.th = spawn native_async_part(voidptr(h), wf)
	return voidptr(h)
}

// native_async_part runs a future's worker in an arena of its own, given back
// whole when it returns when its answer is a scalar (already in the env's
// first word); a kept future's arena (h.keep, piece 6) stays for the join
// when the body answered; a host call is not the worker's to make
fn native_async_part(hp voidptr, wf voidptr) int {
	h := unsafe { &NAsync(hp) }
	mut a := NArena{
		nocap: h.nocap
	}
	mut ap := unsafe { &a }
	if h.keep {
		ap = h.ar
	}
	mut depth := 0
	c := NativeCtx{
		sig:     h.c.sig
		pow_:    h.c.pow_
		sqrt_:   h.c.sqrt_
		alloc:   h.c.alloc
		arena:   voidptr(ap)
		mark:    h.c.mark
		release: h.c.release
		fmtf:    h.c.fmtf
		hcall:   h.c.hcall
		hctx:    unsafe { nil }
		par:     h.c.par
		depth:   unsafe { voidptr(&depth) }
	}
	f := NativeParFn(wf)
	rc := f(voidptr(&c), h.env, 0, 1)
	if !h.keep || rc != 0 {
		ap.free_all()
	}
	return rc
}

// native_async_join is ctx->asyw: waits for future HP's thread; 0 with its
// answer word in RES, or 1 when its body did not answer (the native run then
// bails, and the compiled tree runs the future in place). A kept future's
// arena (piece 6) is adopted by the spawner's (CP's): its answer points
// into it, and a release to a mark taken before the [?let] gives it back
fn native_async_join(cp voidptr, hp voidptr, res &u64) int {
	if isnil(hp) {
		return 1
	}
	mut h := unsafe { &NAsync(hp) }
	mut rc := h.th.wait()
	if rc == 0 && h.keep {
		p := unsafe { &NativeCtx(cp) }
		mut w := h.ar
		if isnil(cp) || isnil(p.arena) {
			w.free_all()
			rc = 1
		} else {
			mut ca := unsafe { &NArena(p.arena) }
			native_arena_adopt(mut ca, mut w)
		}
	}
	if rc == 0 {
		unsafe {
			*res = *(&u64(h.env))
		}
	} else if native_trace {
		native_tr('cx-native: a future on a thread did not answer')
	}
	g_native_async_mu.lock()
	g_native_async_n--
	g_native_async_mu.unlock()
	unsafe {
		free(h.env)
		free(h)
	}
	return rc
}

fn native_par_no_host(hp voidptr, id i64, args &u64, n i64, out &u64) int {
	return 1
}

// native_host_call_g: a host site of an impure def's native run, before any
// effect site acted (hctx.acted 0), runs with the walker hole open on this
// thread (cx_eff_hole, https://github.com/cx-home/cx-core-code/issues/419):
// a 'cn' site's compiled tree (its own walker holes, whose exec_wlit guard is
// off in a CRun without eff_ok) or a site that pulls a lazy iterator a
// 'wlazy' site built ([$first], [$nth] over [?take-while S [using F]]: F runs
// at the pull) may meet an effect-point directive or a [par] fan-out, and
// nothing marks the run as acted — a later bail would run the def again on
// the walker and the effect would act twice. Under the guard it raises
// before it acts and the site bails: nothing acted, the walker's one re-run
// acts; so does a site during which an impure call was refused (S3 of
// https://github.com/cx-home/cx-core-code/issues/420 — a catching form may
// have answered for it). Once an effect site acted a later bail is refused,
// never re-run (Q1 (a)): no hole guard, and the compiled-run guard is lifted
// (S1). The effect sites ('eff', 'bfn', 'fcomp') lift the guards as they
// always did; a 'wlit' site opens its own hole guard (native_wlit_guarded).
// CX_EFF_HOLE_GUARD=0, CX_NATIVE_ACTED_LIFT=0, CX_NATIVE_REFUSE_BAIL=0 are the
// mutant arms.
@[noinline]
fn native_host_call_g(hp voidptr, id i64, args &u64, n i64, out &u64) int {
	hc := unsafe { &NHostCtx(hp) }
	if isnil(hc) || !hc.impure || id < 0 || id >= i64(hc.hosts.len) {
		return native_host_call_x(hp, id, args, n, out)
	}
	if hc.hosts[int(id)].gpass {
		return native_host_call_x(hp, id, args, n, out)
	}
	k := hc.hosts[int(id)].kind
	if hc.acted != 0 {
		if native_test_refuse_note {
			// CX_TEST_REFUSE_NOTE=1 (a test): a refusal noted during a site
			// after an effect acted, as another thread's compiled run would
			// note one (cx_crun_aborts is process-wide; no single-thread
			// program reaches it here: a nested compiled run refuses an
			// impure callee before the walker meets it) — the S2 row of
			// https://github.com/cx-home/cx-core-code/issues/420
			C.cx_crun_abort_note()
		}
		// S1 (https://github.com/cx-home/cx-core-code/issues/420): after an
		// effect acted a bail is refused, never re-run, so an impure call the
		// site makes is refused for nothing — it runs with the compiled-run
		// guard lifted, as an effect site's call does
		// Rule L (https://github.com/cx-home/cx-core-code/issues/467): under
		// a guard another run owns the call meets that guard, unlifted
		if native_acted_lift_off || native_lift_foreign_q() {
			return native_host_call_x(hp, id, args, n, out)
		}
		g := C.cx_crun_guard()
		crun_lift_unlogged()
		rc := native_host_call_x(hp, id, args, n, out)
		C.cx_crun_set_guard(g)
		return rc
	}
	c0 := C.cx_crun_aborts()
	mut rc := 0
	if k == 'wlit' || eff_hole_guard_off {
		rc = native_host_call_x(hp, id, args, n, out)
	} else {
		h0 := C.cx_eff_hole()
		a0 := C.cx_eff_hole_aborts()
		C.cx_eff_hole_set(h0 + 1)
		rc = native_host_call_x(hp, id, args, n, out)
		C.cx_eff_hole_set(h0)
		if C.cx_eff_hole_aborts() != a0 {
			if native_trace {
				native_tr('cx-native: ${k} host ${id}: the hole guard raised (acted ${hc.acted})')
			}
			return 1
		}
	}
	if !native_refuse_bail_off && C.cx_crun_aborts() != c0 {
		// S3 (https://github.com/cx-home/cx-core-code/issues/420,
		// https://github.com/cx-home/cx-core-code/issues/421): an impure call
		// was refused during the site — a catching form may have answered
		// for it — and nothing has acted: the site bails, the walker's one
		// run acts
		if native_trace {
			native_tr('cx-native: ${k} host ${id}: a call was refused in it (acted 0)')
		}
		return 1
	}
	return rc
}

// native_hosts_gpass sets NHost.gpass on a unit's host sites (native_unit_of)
fn native_hosts_gpass(hosts []NHost) {
	mut hs := unsafe { hosts }
	for i in 0 .. hs.len {
		k := hs[i].kind
		hs[i] = NHost{
			...hs[i]
			gpass: k == 'eff' || k == 'bfn' || k == 'fcomp' || k == 'gdrop'
		}
	}
}

// native_host_call_x: the dispatch alone — its paths run out of line in @[noinline] helpers, so its
// frame holds only its saves and the few locals every call writes (native_host_frame_test's bar, 0x400):
// clang colored the paths' locals into shared slots a taken path never wrote, and a stale pointer from a
// dead deeper frame read as a GC root there (cx-private#2119)
fn native_host_call_x(hp voidptr, id i64, args &u64, n i64, out &u64) int {
	mut hc := unsafe { &NHostCtx(hp) }
	if isnil(hc) || isnil(hc.env) || isnil(hc.ni) || id < 0 || id >= i64(hc.hosts.len) {
		return 1
	}
	// the site read in place: a copy of its record for each call was two
	// block copies a host call (cx-private#2052: fasta makes 8 million)
	h := unsafe { &hc.hosts[int(id)] }
	if i64(h.tys.len) != n {
		return 1
	}
	if native_trace && hc.ni.pkn() > 0 {
		native_host_trace_who(mut hc, h)
	}
	if h.perr {
		prc := native_host_perr(mut hc, h, args, out)
		if prc >= 0 {
			return prc
		}
	}
	if h.kind == 'eff' || h.kind == 'bfn' {
		return native_host_eff(mut hc, h, int(id), args, out)
	}
	if h.kind == 'pgive' {
		return native_host_pgive(mut hc, h, args, n, out)
	}
	if h.kind == 'gdrop' {
		// a forget site (NGen.gen_fresh_drop): native code has copied its
		// texts; native_host_call forgets them (NHost.drop) once this answers
		unsafe {
			*out = 0
		}
		return 0
	}
	if h.kind in ['skeep', 'sfind', 'sget', 'sret'] {
		return native_side_err(mut hc, h, args, n, out)
	}
	if h.kind == 'opack' && n == 2 && h.skinds.len == 0 && !isnil(h.tys[1]) && h.tys[1].k == .opq
		&& !isnil(h.rt) && h.rt.k == .i64_ {
		return native_host_opack1(mut hc, h, args, out)
	}
	if h.kind == 'opackh' {
		// a loop's one opaque yield packed (opq_pack_held): the list back to L0, then the
		// value put again at L0 — the answer — or, a row of one of the call's sinks, nothing
		// put and its handle answered (NIn.opq_pack_held)
		if n != 2 || isnil(h.tys[1]) || h.tys[1].k != .opq {
			return 1
		}
		l0 := int(i64(unsafe { args[0] }))
		if l0 < 0 || l0 > hc.ni.opqs.len {
			return 1
		}
		r := hc.ni.opq_pack_held(l0, unsafe { args[1] }, h.tys[1])
		unsafe {
			*out = r
		}
		return 0
	}
	if h.kind != '' {
		return native_host_knode(mut hc, h, id, args, n, out)
	}
	if h.bname != '' || h.op != '' {
		return native_host_bfn(mut hc, h, args, n, out)
	}
	return native_host_closure(mut hc, h, args, n, out)
}

@[noinline]
fn native_host_trace_who(mut hc NHostCtx, h &NHost) {
	// native_host_trace_who: native_host_call_x's trace_who path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test)
	mut x := hc.ni.px
	x.who = if h.kind != '' { h.kind } else if h.bname != '' { h.bname } else { h.name }
}

// (-1: no argument is an err, the call goes on)
@[noinline]
fn native_host_perr(mut hc NHostCtx, h &NHost, args &u64, out &u64) int {
	// native_host_perr: native_host_call_x's perr path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test)
	// the held value's own call over a value that may be an err: an err
	// argument is the answer, the call not made (NHost.perr)
	for i, t in h.tys {
		if isnil(t) || !t.merr {
			continue
		}
		// (the err test keeps nothing: a packed row stays the run's, NIn.pkpeek)
		hc.ni.pkpeek++
		a := hc.ni.from_native(unsafe { args[i] }, t)
		hc.ni.pkpeek--
		if a.is_element() && is_err_value(a) {
			av := hc.ni.to_native(a, h.rt) or { return 1 }
			unsafe {
				*out = av
			}
			return 0
		}
	}
	return -1
}

@[noinline]
fn native_host_opack1(mut hc NHostCtx, h &NHost, args &u64, out &u64) int {
	// native_host_opack1: native_host_call_x's opack1 path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test)
	// a round's one opaque answer packed (opq_pack: a fold whose
	// accumulator is an effect's answer — cx-private#2052, fasta's 4.17
	// million written lines each made this call): the list back to L0 and
	// the value put again, as the general path below does it, with no node
	// list made for the two arguments
	l0 := int(i64(unsafe { args[0] }))
	if l0 < 0 || l0 > hc.ni.opqs.len {
		return 1
	}
	hc.ni.pkpeek++
	kept := hc.ni.from_native(unsafe { args[1] }, h.tys[1])
	hc.ni.pkpeek--
	hc.ni.pk_before_drop(l0)
	hc.ni.opqs.trim(l0)
	if !isnil(hc.ni.gv) {
		hc.ni.sinks_drop(l0)
	}
	hc.ni.opqs << kept
	hc.ni.pk_after_drop()
	unsafe {
		*out = 0
	}
	return 0
}

// native_wlit_eval: a 'wlit' host's walker evaluation (eval_literal, or
// wnode_eval_in over another node), none where the site leaves the call to
// the compiled tree
fn native_wlit_eval(hc &NHostCtx, h &NHost, knodes []cx.Node) ?cx.Node {
	mut kres := cx.Node{}
	lit := h.kast[0]
	if lit is cx.ProgramLiteral {
		if h.cfree.len > 0 {
			// the literal's holes (wlit_holes, cx-private#2047): the
			// names bound to the values handed in, put back after
			if knodes.len != h.cfree.len {
				return none
			}
			mut env := unsafe { *hc.env }
			if fds := wlit_foreign_scope(h.ds, env) {
				// the literal of a def of another scope (a library def
				// inlined into this unit): in that def's own scope, as
				// the walker's call of it evaluates it — a sibling def a
				// hole calls has no closure in this run's env, and the
				// bail came after the unit's effect calls
				// (https://github.com/cx-home/cx-private/issues/2101)
				kres = wlit_eval_scoped(&lit, fds, h.cfree, knodes, []bool{}, mut
					env) or { return none }
			} else {
				mut saves := []BindSave{cap: h.cfree.len}
				for i, k in h.cfree {
					saves << env.bind_save(k)
					env.bind_set(k, knodes[i])
				}
				lres := eval_literal(&lit, mut env) or {
					for i, k in h.cfree {
						env.bind_restore(k, saves[i])
					}
					return none
				}
				for i, k in h.cfree {
					env.bind_restore(k, saves[i])
				}
				kres = lres
			}
		} else {
			// a call in a hole-free literal resolves through the env;
			// an empty MatchEnv{} has no state (exec_wlit)
			mut env := unsafe { *hc.env }
			if fds := wlit_foreign_scope(h.ds, env) {
				kres = wlit_eval_scoped(&lit, fds, []string{}, []cx.Node{}, []bool{}, mut
					env) or { return none }
			} else {
				kres = eval_literal(&lit, mut env) or { return none }
			}
		}
		// an err anywhere in the literal's answer leaves the call to
		// the compiled tree, whose bail is the walker's turn (exec_wlit)
		if kres.has_err() || (kres.is_element() && is_err_value(kres)) {
			return none
		}
	} else {
		// a walker hole over another node (wnode_holes,
		// https://github.com/cx-home/cx-core-code/issues/413 P3): the
		// walker's evaluation with the names bound (exec_wnode)
		mut env := unsafe { *hc.env }
		if knodes.len != h.cfree.len {
			return none
		}
		kres = wnode_eval_in(h.ds, lit, h.cfree, knodes, []bool{}, mut env) or { return none }
		if kres.has_err() || (kres.is_element() && is_err_value(kres)) {
			return none
		}
	}
	return kres
}

// native_wlit_guarded: a 'wlit' host of an impure def's native run evaluates
// with the walker hole open on this thread (cx_eff_hole,
// https://github.com/cx-home/cx-core-code/issues/419): an effect-point
// directive the walker meets in it — in its text, in a closure it runs or on
// a [par] worker's thread, which carries the hole
// (https://github.com/cx-home/cx-core-code/issues/440) — raises before it
// acts (eff_hole_refuse; an impure builtin call is the crun guard's, refused
// before it acts). On that
// raise nothing in the hole acted: no effect site has acted yet in this run
// (after one acted the hole is evaluated once, unguarded, and marks the run,
// https://github.com/cx-home/cx-core-code/issues/420 S1), so the site bails
// and the walker's one re-run acts. CX_EFF_HOLE_GUARD=0 is the mutant arm.
fn native_wlit_guarded(mut hc NHostCtx, h &NHost, knodes []cx.Node, id i64) ?cx.Node {
	if !hc.impure || eff_hole_guard_off {
		return native_wlit_eval(&hc, h, knodes)
	}
	if hc.acted != 0 {
		// after an effect acted a bail is refused, never re-run (Q1 (a)): the
		// hole is evaluated once, guard not opened, and counts as an effect
		// site that acted (https://github.com/cx-home/cx-core-code/issues/420 S1)
		v := native_wlit_eval(&hc, h, knodes) or { return none }
		hc.acted++
		hc.eat = int(id)
		return v
	}
	h0 := C.cx_eff_hole()
	a0 := C.cx_eff_hole_aborts()
	C.cx_eff_hole_set(h0 + 1)
	r := native_wlit_eval(&hc, h, knodes)
	C.cx_eff_hole_set(h0)
	if C.cx_eff_hole_aborts() == a0 {
		return r
	}
	if native_trace {
		native_tr('cx-native: wlit host ${id}: the hole guard raised (acted ${hc.acted})')
	}
	return none
}

@[noinline]
fn native_host_knode(mut hc NHostCtx, h &NHost, id i64, args &u64, n i64, out &u64) int {
	// native_host_knode: native_host_call_x's knode path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test)
	// the opaque list's own bookkeeping reads keep nothing (NIn.pkpeek),
	// and their few arguments are read into this frame — no list made
	// for a test of one value (a row's empty-yield test, cx-private#2052)
	pkb := h.kind == 'opack' || h.kind == 'absent' || h.kind == 'olen' || h.kind == 'emptyyield'
	mut kbuf := [4]cx.Node{}
	mut knodes := if pkb && n <= 4 && h.skinds.len == 0 {
		native_frame_list(unsafe { &kbuf[0] }, 4)
	} else {
		[]cx.Node{cap: int(n)}
	}
	if pkb {
		hc.ni.pkpeek++
	}
	for i in 0 .. int(n) {
		if i < h.skinds.len && h.skinds[i] == 'splice' && native_par_sink_on() {
			// F1b (https://github.com/cx-home/cx-private/issues/2119): a spliced [par]
			// map's items are read from the native array straight into the literal's
			// list — through from_native they were a list, the eager iterator's copy
			// of it and the literal's own list grown a push at a time (four blocks of
			// 0.38 MB at 16,000 rows)
			if its := hc.ni.par_iter_items(unsafe { args[i] }, h.tys[i]) {
				if knodes.len == 0 {
					knodes = unsafe { its }
				} else {
					knodes << its
				}
				continue
			}
		}
		item := hc.ni.from_native(unsafe { args[i] }, h.tys[i])
		if i < h.skinds.len && h.skinds[i] == 'splice' {
			// a [?splice] item adopts its value's members, as the
			// compiled tree's exec_seq / exec_arr (cx-private#2046 item G)
			splice_value_into(item, mut knodes)
			continue
		}
		if h.kind == 'seq' && i < h.kast.len {
			// the compiled tree's .seq: an absent item contributes
			// nothing unless it is a sequence literal's, a bare word
			// item its string
			ast := h.kast[i]
			if is_absence_node(item) && !(ast is cx.ProgramLiteral && ast.kind == .sequence_lit) {
				continue
			}
			knodes << bare_collection_item_string(ast, item)
			continue
		}
		knodes << item
	}
	if pkb {
		hc.ni.pkpeek--
	}
	mut kres := cx.Node{}
	if h.kind == 'const' {
		kres = h.knode
	} else if h.kind == 'wlit' {
		kres = native_wlit_guarded(mut hc, h, knodes, id) or { return 1 }
	} else if h.kind == 'strhole' {
		// a [?str] hole over an opaque value (cx-private#1991): the
		// walker's own rendering; a hole it refuses (a non-scalar) leaves
		// the call to the compiled tree, whose bail raises it
		if knodes.len != 1 {
			return 1
		}
		kres = cx.mk_string(render_str_hole_value(knodes[0]) or { return 1 })
	} else if h.kind == 'absent' || h.kind == 'id' {
		// [?else E D] over a value that may be absent (cx-private#1992):
		// 'absent' is eval_else's test (an err leaves the call to the
		// compiled tree, whose rule passes some codes through); 'id' is E
		// read back in D's shape
		if knodes.len != 1 || (knodes[0].is_element() && is_err_value(knodes[0])) {
			return 1
		}
		kres = if h.kind == 'absent' { cx.mk_bool(is_empty_absence(knodes[0])) } else { knodes[0] }
	} else if h.kind == 'emptyyield' {
		// a [?for]'s opaque yield: the empty sequence the answer drops
		// (for_yield_is_empty, cx-private#2049)
		if knodes.len != 1 {
			return 1
		}
		kres = cx.mk_bool(for_yield_is_empty(knodes[0]))
	} else if h.kind == 'path' {
		if knodes.len != 1 {
			return 1
		}
		if h.rt.merr && knodes[0].is_element() && is_err_value(knodes[0]) {
			// a step of an err is the err, as the walker reads it, kept
			// where the site's shape carries it (NTy.merr)
			kres = knodes[0]
		} else if h.tys.len == 1 && !isnil(h.tys[0]) && h.tys[0].osrc == 'csvrow' {
			// a csv row's member (cx-core-code#270): the row is the
			// walker's lazy record over the stream — the cell read is the
			// source's own read effect, made here as the walker makes it
			// (the guard lifted as an 'eff' site lifts it; under it the
			// read answered E_CAP_DENIED and cx-private#2047 refused the
			// run)
			if native_lift_foreign() {
				return 1
			}
			mut penv := unsafe { *hc.env }
			og := C.cx_crun_guard()
			crun_lift_unlogged()
			kres = apply_value_path(knodes[0], h.steps, mut penv, true) or {
				C.cx_crun_set_guard(og)
				return 1
			}
			C.cx_crun_set_guard(og)
		} else {
			mut penv := unsafe { *hc.env }
			kres = apply_value_path(knodes[0], h.steps, mut penv, true) or { return 1 }
		}
	} else if h.kind == 'cn' {
		// the compiled tree's own evaluation of the node over the slot
		// and free-name values it reads (cx-private#2000); a bail, a tail
		// call or a loop exit leaves the call to the compiled tree. A site
		// taken lazily from a record is filled first (cx-core-code#268)
		if !isnil(h.clz) && !native_cn_lazy_fill(h, int(id)) {
			return 1
		}
		if isnil(h.cn) || isnil(h.cd) || knodes.len != h.cslots.len + h.cfree.len {
			return 1
		}
		mut capm := map[string]cx.Node{}
		for i, nm in h.cfree {
			capm[nm] = knodes[h.cslots.len + i]
		}
		mut r := CRun{
			ds: h.ds
			cd: h.cd
		}
		if capm.len > 0 {
			r.cap = &capm
		}
		r.slots = []cx.Node{len: h.cd.nslots}
		for i, sl in h.cslots {
			r.slots[sl] = knodes[i]
		}
		mut cenv := unsafe { *hc.env }
		cv, cc := r.exec(h.cn, mut cenv)
		if cc != .val {
			return 1
		}
		kres = cv
		// a [?fn] value (cn_fn_val_stays) is the closure exec_fn_val
		// makes, no code of the def run off native (cx-private#2048,
		// family J): its body runs when called, natively in OUT
		if native_strict_on && !cn_fn_val_stays(h) {
			native_fall_cd(h.cd, 'a node the native subset has no arm for ran on the compiled tree (host site ${id}: ${cn_desc(h.cn)})',
				hc.env)
		}
	} else if h.kind == 'narrow' {
		// a value that may be an err passed on (NGen.narrow): an err ends
		// the run with it as the answer (errors case (ii)); any other
		// value is answered as it is
		if knodes.len != 1 {
			return 1
		}
		if knodes[0].is_element() && is_err_value(knodes[0]) {
			if h.keep {
				// below a kept comprehension's yield (NHost.kskip)
				return native_keep_err(mut hc, h, knodes[0], out)
			}
			hc.eret = knodes[0]
			hc.has_eret = true
			return 1
		}
		kres = knodes[0]
	} else if h.kind == 'cast' {
		// [cast V :bigint] (cx-private#2046 item I): the compiled tree's
		// cast_value
		if knodes.len != 1 {
			return 1
		}
		kres = cast_value(knodes[0], h.knode)
	} else if h.kind == 'wlazy' || h.kind == 'dlazy' {
		// a lazy [?take-while] / [?drop-while] / [?drop] (gen_lazy_iter,
		// cx-private#2046): the walker's own iterator
		kres = native_lazy_iter_host(h, knodes, hc.env) or { return 1 }
	} else if h.kind == 'lblk' {
		// a fused line join's block (gen_ljoin, cx-private#2121)
		kres = native_lblk_host(knodes, hc.env) or { return 1 }
	} else if h.kind == 'jfat' {
		// [$concat PRE… [$str:join [$re:find-all-text RX S] SEP] LIT…]: the
		// walker's fused join written into one buffer with the texts
		// around it (exec_concat_jfat; cx-examples#249) — no member per
		// match, no sequence, no second copy (cx-private#2052:
		// reverse-complement's `reversed` made 2,080,000 line strings)
		if knodes.len != 5 {
			return 1
		}
		kres = native_jfat_host(h, knodes, mut hc) or { return 1 }
	} else if h.kind == 'fcomp' {
		// a comprehension over columnar data handed to the columnar
		// engine (CCtx.col_comp, cx-private#2047; the native census's
		// items K and O): the interpreter's own evaluation of it, its
		// fused passes and their kernels, over the holes' values. Its
		// reader's pulls act, so the site counts as an effect that acted
		// (an 'eff' site's rule: a bail after it is refused, never run
		// again). A comprehension there the columnar pass declined (the
		// walker's loop ran it) is named a fall: native code did not run
		// it, the walker did.
		if knodes.len != h.cfree.len || h.kast.len != 1 {
			return 1
		}
		// Rule L (https://github.com/cx-home/cx-core-code/issues/467, row
		// fn-fcomp): fcomp_eval lifts the guard; under a guard another run
		// owns a step value the comprehension calls would act in that run
		// unmarked — the site bails before the interpreter starts
		if native_lift_foreign() {
			if native_trace {
				native_tr('cx-native: fcomp host ${id}: the guard is not this run\'s, the comprehension is refused (acted ${hc.acted})')
			}
			return 1
		}
		mut env := unsafe { *hc.env }
		d0 := g_for_declined
		// a small table is the columnar engine's here too (fused_floor)
		small0 := g_fused_small
		g_fused_small = true
		res := fcomp_eval_keep(h.kast[0], h.cfree, knodes, h.klet, mut env) or {
			g_fused_small = small0
			hc.acted++
			hc.eat = int(id)
			mut oenv := unsafe { &MatchEnv(hc.env) }
			native_raise_set(mut oenv, err)
			return 1
		}
		g_fused_small = small0
		hc.acted++
		hc.eat = int(id)
		if g_for_declined != d0 && native_strict_on {
			fpos := cx.program_node_position(h.kast[0])
			native_fall('a comprehension at ${fpos.line}:${fpos.col}', 'the columnar pass declined it (${g_for_declined_why})')
		}
		if res.is_element() && is_err_value(res) && !h.rt.errv && !h.rt.merr {
			hc.eret = res
			hc.has_eret = true
			return 1
		}
		kres = res
	} else if h.kind == 'oseq' {
		// a [?for] over an opaque collection (cx-private#2047): its items
		// as a sequence, each opaque — a list, array or sequence the
		// walker would walk item by item; an iterator not read through,
		// a map, a set or any other value leaves the run
		if knodes.len != 1 {
			return 1
		}
		a := knodes[0]
		if a.is_map_node() {
			return 1
		}
		if _ := arr_pvec_of(a) {
			return 1
		}
		items := native_seq_items(a) or { return 1 }
		kres = cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: items
		})
	} else if h.kind == 'olen' {
		// a loop's entry: the opaque list's length (cx-private#2046 item I)
		kres = cx.mk_int(i64(hc.ni.opqs.len))
	} else if h.kind == 'onext' {
		// item IDX of an opaque sequence (gen_for's host-iterated loop
		// over [$csv:rows …]'s rows, cx-core-code#270), read as the
		// walker's own iteration reads it — an iterator pulled one item
		// on, a trimmed single-use stream keeping only the item read —
		// kept in the opaque list and answered as its index; -1 past the
		// end; the source's err ends the run (the walker's for_ over it
		// answers the err)
		if knodes.len != 2 {
			return 1
		}
		idx := i64(unsafe { args[1] })
		mut penv := unsafe { *hc.env }
		// the read is the source's own effect, made once here as the
		// walker's iteration makes it (an 'eff' site's guard lift): under
		// the compiled-run guard it answered E_CAP_DENIED 'read effect
		// deferred to the walker' and cx-private#2047 refused the run
		if native_lift_foreign() {
			return 1
		}
		og := C.cx_crun_guard()
		crun_lift_unlogged()
		item, end := iter_read_or_end(knodes[0], idx, mut penv) or {
			C.cx_crun_set_guard(og)
			return 1
		}
		C.cx_crun_set_guard(og)
		if end {
			kres = cx.mk_int(-1)
		} else {
			hc.ni.opqs << item
			kres = cx.mk_int(i64(hc.ni.opqs.len - 1))
		}
	} else if h.kind == 'opack' {
		// a loop's [continue]: the list back to the entry length L0, the
		// opaque names' values put again in order — native code reads
		// them at L0, L0 + 1, … (cx-private#2046 item I)
		l0 := int(i64(unsafe { args[0] }))
		if knodes.len < 1 || l0 < 0 || l0 > hc.ni.opqs.len {
			return 1
		}
		// the dropped answers leave the list's buffer (trim keeps them in
		// the slots past its length, where the collector still marks them),
		// and the dead stack under the native frame is scrubbed as a walker
		// or compiled [?let] binding's is (scrub_point): a native recursion
		// reading a bytes chunk a level kept each level's 3 MiB read image
		// marked through both (https://github.com/cx-home/cx-private/issues/2052)
		hc.ni.pk_before_drop(l0)
		for i in l0 .. hc.ni.opqs.len {
			hc.ni.opqs[i] = cx.Node{}
		}
		hc.ni.opqs.trim(l0)
		if !isnil(hc.ni.gv) {
			hc.ni.sinks_drop(l0)
		}
		for x in knodes[1..] {
			hc.ni.opqs << x
		}
		hc.ni.pk_after_drop()
		scrub_point()
		kres = cx.mk_int(0)
	} else if h.kind == 'seq' || h.kind == 'arr' {
		kres = if h.kind == 'arr' {
			mk_arr_value(knodes) // cx-examples#249
		} else {
			cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: knodes
			})
		}
	} else {
		return 1
	}
	if kres.is_element() && is_err_value(kres) && !h.rt.merr {
		return 1
	}
	kv := hc.ni.to_native(kres, h.rt) or { return 1 }
	unsafe {
		*out = kv
	}
	return 0
}

@[noinline]
fn native_host_bfn(mut hc NHostCtx, h &NHost, args &u64, n i64, out &u64) int {
	// native_host_bfn: native_host_call_x's bfn path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test)
	mut bnodes := []cx.Node{cap: int(n)}
	for i in 0 .. int(n) {
		bnodes << hc.ni.from_native(unsafe { args[i] }, h.tys[i])
	}
	// the owned limb lane first (NHost.own): the compiled tree's bigint
	// arithmetic and idiv, in an owned operand's own buffer; any other
	// pair of values takes the evaluator's own builtin / operator
	bres := if h.own.len == 2 && bnodes.len == 2 {
		if h.bname != '' {
			native_big_idiv(bnodes[0], bnodes[1], h.own[0]) or {
				invoke_builtin(h.bname, bnodes) or { return 1 }
			}
		} else {
			compiled_big_op_owned(h.op, bnodes[0], bnodes[1], h.own[0], h.own[1]) or {
				eval_operator_element(h.op, bnodes) or { return 1 }
			}
		}
	} else if h.bname != '' {
		invoke_builtin(h.bname, bnodes) or { return 1 }
	} else {
		eval_operator_element(h.op, bnodes) or { return 1 }
	}
	if bres.is_element() || is_absence_node(bres) {
		return 1
	}
	bv := hc.ni.to_native(bres, h.rt) or { return 1 }
	unsafe {
		*out = bv
	}
	return 0
}

@[noinline]
fn native_host_closure(mut hc NHostCtx, h &NHost, args &u64, n i64, out &u64) int {
	// native_host_closure: native_host_call_x's closure path, out of line (cx-private#2119: its locals were colored slots of every host call's frame; native_host_frame_test).
	// Its own paths run out of line too — the packed bytes, the spliced rows' concat, the arguments read, the call: this frame stays on the stack while the def
	// runs, and with the concat's locals beside the call's a slot no taken path wrote kept a dropped text through the def's collections (box-p p6f/gd2.rc)
	if isnil(h.ds) {
		return 1
	}
	clp := scope_closure_ptr(h.ds, h.name)
	if isnil(clp) || clp.declared_impure || clp.has_effects {
		return 1
	}
	if h.bpack && n == 2 {
		prc := native_host_closure_bpack(mut hc, h, args, out)
		if prc >= 0 {
			return prc
		}
	}
	mut nodes := []cx.Node{cap: int(n)}
	if native_host_bcat(h, n) {
		brc := native_host_closure_bcat(mut hc, h, args, mut nodes, out)
		if brc >= 0 {
			return brc
		}
	} else {
		native_host_nodes(mut hc, h, args, int(n), mut nodes)
	}
	return native_host_closure_run(mut hc, h, clp, nodes, out)
}

// native_host_nodes: a host call's first N arguments read back, in order
@[noinline]
fn native_host_nodes(mut hc NHostCtx, h &NHost, args &u64, n int, mut nodes []cx.Node) {
	for i in 0 .. n {
		nodes << hc.ni.from_native(unsafe { args[i] }, h.tys[i])
	}
}

// native_host_closure_bpack: the closure path's packed-bytes answer — 0 answered, 1 the
// run bails, -1 the call goes on as any other
@[noinline]
fn native_host_closure_bpack(mut hc NHostCtx, h &NHost, args &u64, out &u64) int {
	if pres := native_bytes_pack(hc.ni, args, h.tys) {
		pv := hc.ni.to_native(pres, h.rt) or { return 1 }
		unsafe {
			*out = pv
		}
		return 0
	}
	return -1
}

// native_host_closure_bcat: bytes:concat over `([?splice X])`, X a native collection of
// opaque rows: rows that are one sink's slots in order, the image whole, answer the
// image — no list is made of them (0; 1 the run bails); any other rows are read into
// the literal's sequence as its 'seq' site read them, NODES takes it and the def is
// called over it (-1)
@[noinline]
fn native_host_closure_bcat(mut hc NHostCtx, h &NHost, args &u64, mut nodes []cx.Node, out &u64) int {
	if img := hc.ni.sink_image_of_rows(unsafe { args[0] }, h.tys[0]) {
		if native_trace {
			native_tr('cx-native: [par] map: the concat of its spliced rows answered the image (no list made of the rows)')
		}
		iv := hc.ni.to_native(img, h.rt) or { return 1 }
		unsafe {
			*out = iv
		}
		return 0
	}
	mut its := []cx.Node{}
	mut direct := false
	if native_par_sink_on() {
		if r := hc.ni.par_iter_items(unsafe { args[0] }, h.tys[0]) {
			its = unsafe { r }
			direct = true
		}
	}
	if !direct {
		splice_value_into(hc.ni.from_native(unsafe { args[0] }, h.tys[0]), mut its)
	}
	if native_trace {
		native_tr('cx-native: [par] map: the concat of its spliced rows read ${its.len} rows into a list')
	}
	nodes << cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: its
	})
	return -1
}

// native_host_closure_run: the def called over NODES at the site's position, its
// answer written in the site's shape
@[noinline]
fn native_host_closure_run(mut hc NHostCtx, h &NHost, clp &Closure, nodes []cx.Node, out &u64) int {
	mut env := unsafe { *hc.env }
	so, sd, sk := native_site_enter(&env, h.name, h.line, h.col)
	res := compiled_call_closure(clp, nodes, mut env) or {
		native_site_leave(&env, so, sd, sk)
		return 1
	}
	native_site_leave(&env, so, sd, sk)
	// an absent answer travels opaque as the very node, and an empty sequence as an empty native one (cx-private#2047: re:find-all over an
	// empty text, reverse-complement's main under the strict check's empty input); a
	// shape that cannot hold it leaves the call to the compiled tree
	if h.keep && res.is_element() && is_err_value(res) {
		return native_keep_err(mut hc, h, res, out)
	}
	if (is_absence_node(res) && h.rt.k != .opq && !(h.rt.k == .arr && !h.rt.array))
		|| (res.is_element() && is_err_value(res) && !h.rt.merr) {
		return 1
	}
	v := hc.ni.to_native(res, h.rt) or { return 1 }
	unsafe {
		*out = v
	}
	return 0
}

// native_host_eff is an 'eff' host site (cx-private#2047, the design §1): what
// exec_call_e does, in the same order — the arguments read back, the call's
// position made current, the run's guard lifted for the call alone, the
// walker's own call (dispatch_call_fallback for an impure native, the def's
// own call for an impure def, compiled_call_closure: its native function when
// it has one), the guard and position restored — and the answer written in
// the site's shape. 1 (the run bails) when no native answers the name: before
// any effect acted the def then runs on the walker, after one the run's answer
// is a refusal (native_try_x, Q1 (a)). An err the site's shape does not take
// ends the run with it as the answer (errors case (ii)); an error the call
// raised ends it, and the call that ran the def raises it unchanged (case
// (iii), MatchEnv.native_raise).
@[noinline]
fn native_host_eff(mut hc NHostCtx, h &NHost, id int, args &u64, out &u64) int {
	// each path out of line (the write lane, the joined write's texts, the arguments read, the stdlib builtin, the call): this frame stays on the stack
	// while the host function runs, and holds what its call writes (cx-private#2119, native_host_frame_test)
	if native_wlane_on && h.kind == 'eff' && h.tys.len == 2 && !isnil(h.ds) {
		rc := native_host_write(mut hc, h, id, args, out)
		if rc >= 0 {
			return rc
		}
	}
	mut nodes := []cx.Node{cap: h.tys.len}
	// wj: the texts a write of joined chunks in place made in blocks of its own
	// (a native_wjoin_tag site), kept for the next such write once the write answered
	mut wj := WjOwn{}
	mut wj_made := false
	if h.jname != '' && h.kind == 'eff' && h.jname.starts_with(native_wjoin_tag) {
		wrc := native_host_eff_wjoin(mut hc, h, args, mut nodes, mut wj)
		if wrc < 0 {
			return 1
		}
		wj_made = wrc == 1
	} else {
		native_host_eff_nodes(mut hc, h, args, mut nodes)
	}
	if h.kind == 'bfn' {
		return native_host_eff_bfn(mut hc, h, nodes, out)
	}
	return native_host_eff_call(mut hc, h, id, nodes, wj, wj_made, out)
}

// native_host_eff_wjoin: a joined write's arguments into NODES — 1 its texts were made
// in WJ's blocks, 0 not, -1 the run bails
@[noinline]
fn native_host_eff_wjoin(mut hc NHostCtx, h &NHost, args &u64, mut nodes []cx.Node, mut wj WjOwn) int {
	wnodes, wmade := native_wjoin_nodes(mut hc, h, args, mut wj) or { return -1 }
	nodes << wnodes
	return if wmade { 1 } else { 0 }
}

// native_host_eff_nodes: an 'eff' site's arguments read back, in order
@[noinline]
fn native_host_eff_nodes(mut hc NHostCtx, h &NHost, args &u64, mut nodes []cx.Node) {
	for i, t in h.tys {
		if native_hprof_on {
			pt0 := time.sys_mono_now()
			nodes << hc.ni.from_native(unsafe { args[i] }, t)
			native_hprof_add(h, 2 + i, time.sys_mono_now() - pt0)
			continue
		}
		nodes << hc.ni.from_native(unsafe { args[i] }, t)
	}
}

// native_host_eff_bfn: a pure builtin of the stdlib chain by name, called over NODES
@[noinline]
fn native_host_eff_bfn(mut hc NHostCtx, h &NHost, nodes []cx.Node, out &u64) int {
	pl, pc := eval_pos_snapshot()
	if h.line > 0 {
		unsafe {
			mut slot := &cx_eval_pos
			slot.line = h.line
			slot.col = h.col
			slot.file = h.file
		}
	}
	mut env := unsafe { *hc.env }
	// a pure builtin of the stdlib chain by name (census item D): the
	// walker's entry, the run's guard kept, nothing acted; an err, an
	// absence or a lazy answer leaves the call to the compiled tree
	// an `arr-` / `map-` name is the walker's special-head call
	// (forward_native_call: eval_arr_builtin / eval_map_builtin), not the
	// stdlib chain's: dispatch_call_fallback reaches stdlib_re's map-get,
	// which answers none for a missing member where the walker answers
	// absence (cx-private#2047, j1q3's [$map:get] over a left join's records)
	fwd := h.name.starts_with('arr-') || h.name.starts_with('map-')
	bres := if fwd {
		forward_native_call(h.name, nodes, mut env) or {
			eval_pos_leave(pl, pc)
			return 1
		}
	} else if h.name == native_fstr_name {
		native_fstr_host(nodes, mut env) or {
			eval_pos_leave(pl, pc)
			return 1
		}
	} else {
		dispatch_call_fallback(h.name, nodes, mut env) or {
			eval_pos_leave(pl, pc)
			return 1
		}
	}
	eval_pos_leave(pl, pc)
	// an empty sequence answered for a sequence shape is an empty native
	// one (str-split's, cx-private#2048), as compiled_call_closure's
	// (an err is kept where the site's shape may carry one: NTy.merr)
	if (bres.is_element() && is_err_value(bres) && !h.rt.merr)
		|| (is_absence_node(bres) && h.rt.k != .opq && !(h.rt.k == .arr && !h.rt.array))
		|| bres.is_iterator_node() || bres.is_lazy_record() {
		return 1
	}
	bv := hc.ni.to_native(bres, h.rt) or { return 1 }
	unsafe {
		*out = bv
	}
	return 0
}

// native_host_eff_call: the 'eff' site's own call over NODES — the run's guard lifted
// for the call alone, the answer written in the site's shape
@[noinline]
fn native_host_eff_call(mut hc NHostCtx, h &NHost, id int, nodes []cx.Node, wj WjOwn, wj_made bool, out &u64) int {
	if native_lift_foreign() {
		// Rule L (https://github.com/cx-home/cx-core-code/issues/467): the
		// guard open here is another run's — the call is refused before it
		// acts and the site bails
		if native_trace {
			native_tr('cx-native: eff host ${id}: the guard is not this run\'s, the call is refused (acted ${hc.acted})')
		}
		return 1
	}
	pl, pc := eval_pos_snapshot()
	if h.line > 0 {
		unsafe {
			mut slot := &cx_eval_pos
			slot.line = h.line
			slot.col = h.col
			slot.file = h.file
		}
	}
	mut env := unsafe { *hc.env }
	g := C.cx_crun_guard()
	crun_lift_unlogged()
	mut res := cx.Node{}
	mut got := false
	mut raised := false
	if !isnil(h.ds) {
		clp := native_site_closure(h)
		if !isnil(clp) {
			so, sd, sk := native_site_enter(&env, h.name, h.line, h.col)
			// a command (`[effects …]`) is the walker's own call, which narrows
			// its body to the declared set (invoke_closure_l, code.md §12.2.7)
			if clp.has_effects {
				if r := invoke_closure_l(*clp, nodes, crun_no_labels, mut env) {
					res = r
					got = true
				} else {
					mut oenv := unsafe { &MatchEnv(hc.env) }
					native_raise_set(mut oenv, err)
					raised = true
				}
			} else if r := compiled_call_closure(clp, nodes, mut env) {
				res = r
				got = true
			} else {
				mut oenv := unsafe { &MatchEnv(hc.env) }
				native_raise_set(mut oenv, err)
				raised = true
			}
			native_site_leave(&env, so, sd, sk)
		}
	} else if r := dispatch_call_fallback(h.name, nodes, mut env) {
		res = r
		got = true
	}
	C.cx_crun_set_guard(g)
	eval_pos_leave(pl, pc)
	if !got && !raised {
		return 1
	}
	if !h.rd {
		hc.acted++
		hc.eat = id
	}
	if raised {
		return 1
	}
	if wj_made && res.is_scalar_node() && res.scalar_value().is_null() {
		// the write read the joined text and answered: both blocks wait for the
		// next write (fused_write_join.v)
		wj_give_back(wj)
	}
	return native_host_eff_answer(mut hc, h, res, out)
}

// native_host_eff_answer: an 'eff' site's answer RES handed to native code —
// an err kept on the side list (NHost.keep), an err where the site takes none
// the run's answer (eret), any other value in the site's shape.
fn native_host_eff_answer(mut hc NHostCtx, h &NHost, res cx.Node, out &u64) int {
	if h.keep && res.is_element() && is_err_value(res) {
		return native_keep_err(mut hc, h, res, out)
	}
	if res.is_element() && is_err_value(res) && !h.rt.errv {
		hc.eret = res
		hc.has_eret = true
		return 1
	}
	if h.nores && native_unread_on && h.rt.k == .arr {
		// nothing reads the answer: the empty collection, no item converted
		hdr := unsafe { &u64(native_arena_alloc(&hc.ni.arena, 16)) }
		if !isnil(hdr) {
			unsafe {
				hdr[0] = 0
				hdr[1] = 0
				*out = u64(voidptr(hdr))
			}
			g_native_unread_n++
			return 0
		}
	}
	if native_hprof_on {
		pt0 := time.sys_mono_now()
		v2 := hc.ni.to_native(res, h.rt) or { return 1 }
		native_hprof_add(h, 1, time.sys_mono_now() - pt0)
		unsafe {
			*out = v2
		}
		return 0
	}
	v := hc.ni.to_native(res, h.rt) or { return 1 }
	unsafe {
		*out = v
	}
	return 0
}

// native_hprof_on (CX_NHOST_PROF=1, a measurement switch of
// https://github.com/cx-home/cx-platform-store/issues/99): an 'eff' host
// site's time in the argument conversion (per argument) and in the answer
// conversion, summed per site name and printed on stderr at exit.
// native_unread_on: an unread collection answer is not converted (NHost.nores;
// CX_NATIVE_UNREAD=0: off, every answer converted). g_native_unread_n counts
// the answers left unconverted (the test's reading).
const native_hprof_on = os.getenv('CX_NHOST_PROF') == '1'
const native_unread_on = os.getenv('CX_NATIVE_UNREAD') != '0'

__global (
	g_native_unread_n = u64(0)
	g_nhprof      = map[string][]u64{}
	g_nhprof_hook = false
)

// native_cprof_on (CX_NATIVE_CALL_PROF=1, a measurement switch of
// https://github.com/cx-home/cx-core-code/issues/371): a ready native call's
// time in its argument and free conversion, in the native run, and in the
// answer's read back, with the values the call gave (NIn.give), summed per def
// and printed on stderr at exit — the split native_hprof_on gives a host site,
// for the def's own entry.
const native_cprof_on = os.getenv('CX_NATIVE_CALL_PROF') == '1'

// cn_is_str_test: N is an equality test of a value against a string literal
// ([= $k "mock"]), or an [and] / [or] / [not] over such tests — a kind
// dispatch, not compute: the host-bound rule does not count it as a native
// operation, so a dispatcher whose work is its host calls (the connector's
// c--confine, c--continuation, c--advance: 0.60 G of a 500-page walk native
// against 0 on their compiled form) gets no unit (cx-core-code#371)
fn cn_is_str_test(n &CN) bool {
	if n.k == .op {
		if n.name !in ['=', '!='] || n.kids.len != 2 {
			return false
		}
		for kd in n.kids {
			if !isnil(kd) && kd.k == .lit {
				if t := native_ty(kd.v, 0) {
					if t.k == .str {
						return true
					}
				}
			}
		}
		return false
	}
	if n.k == .logic {
		if n.kids.len == 0 {
			return false
		}
		for kd in n.kids {
			if isnil(kd) || !cn_is_str_test(kd) {
				return false
			}
		}
		return true
	}
	return false
}

// native_dispatch_rule_on: cn_is_str_test's tests are not counted by the
// host-bound rule (cx-core-code#371); CX_NATIVE_DISPATCH_RULE=0 is the off arm
const native_dispatch_rule_on = os.getenv('CX_NATIVE_DISPATCH_RULE') != '0'

// native_hostbound_on: the host-bound refusal at generation (native_gen_q,
// cx-core-code#371); CX_NATIVE_HOSTBOUND=0 turns it off
const native_hostbound_on = os.getenv('CX_NATIVE_HOSTBOUND') != '0'

__global (
	// g_native_hostbound_off: a test's switch of the host-bound refusal, as
	// CX_NATIVE_HOSTBOUND=0 is the process's: an in-process test that
	// generates a small host-calling unit by hand (native_pregive_test.v's
	// one-site unit) reads the generator, not the rule
	g_native_hostbound_off = false
)

__global (
	// g_native_gen_hb: the last generation refused its def host-bound
	// (native_gen_q; read and cleared by native_unit_of, under g_native_mu)
	g_native_gen_hb = false
	// g_native_gen_hbe: that refusal was the even case, as many host call
	// sites as native operations (its mark is native_hb_even's)
	g_native_gen_hbe = false
)

// native_hb_even: the mark of a def refused with as many host call sites as
// native operations is filed apart from the mark of one with more. A
// `cx build --native` training run keeps the first threshold (more host call
// sites than native operations) and does not read this mark, so the build
// links what it linked before: the guide's forms-data-orders example, whose one
// def [* $o@qty $o@price] is the even case, linked no native function under one
// rule and one mark for both (https://github.com/cx-home/cx-core-code/issues/472)
const native_hb_even = u64(0x9e3779b97f4a7c15)

// native_hb_path: the cache's mark that the def of text hash SHASH, signed on
// SIG, is host-bound for this build (native_seed_salt): a later process makes
// no generation for it (each generation costs ~1.4 ms; the connector walk made
// ~100 a run, every one refused, cx-core-code#371)
// HELD: the mark of a held attempt (native_gen_at's guessed answer shapes),
// a file of its own beside the plain attempt's — the host-bound count can
// differ between the two, and neither reads the other's
// (https://github.com/cx-home/cx-core-code/issues/425, design-core422b 12:48)
// SHASH is the def's native_hb_ident, never 0
fn native_hb_path(shash u64, sig []&NTy, held bool) string {
	k := ((shash ^ native_sig_hash(sig)) ^ native_seed_salt) * u64(1099511628211)
	return native_mark_path(k, if held { 'h' } else { '' })
}

__global (
	// the marks folder (native_marks_dir) and the values of the cache
	// folder's environment variables it was resolved from
	g_native_mdir_mu   = sync.new_mutex()
	g_native_mdir      = ''
	g_native_mdir_xdg  = ''
	g_native_mdir_home = ''
	g_native_mdir_set  = false
)

// native_marks_dir: the cache's marks folder, <cache>/cx-native/hb, resolved
// once a process. os.cache_dir() reads the environment and runs a stat and a
// create-folder check at each call; a def's signing reads up to three marks
// (plain, even, kept), and each read resolved the folder again — about 25 µs
// a read, 51 reads a run on connector 75 at 3,000 records
// (https://github.com/cx-home/cx-core-code/issues/473 S7a, pc473-p1a's S6
// profile). The folder is kept beside the values of XDG_CACHE_HOME and HOME
// (USERPROFILE on Windows) it was resolved from, read with no allocation at
// each call: a process (a test) that changes them reads the new folder.
fn native_marks_dir() string {
	xdg := unsafe { &char(C.getenv(c'XDG_CACHE_HOME')) }
	home := $if windows {
		unsafe { &char(C.getenv(c'USERPROFILE')) }
	} $else {
		unsafe { &char(C.getenv(c'HOME')) }
	}
	g_native_mdir_mu.lock()
	if g_native_mdir_set && native_cstr_is(xdg, g_native_mdir_xdg)
		&& native_cstr_is(home, g_native_mdir_home) {
		d := g_native_mdir
		g_native_mdir_mu.unlock()
		return d
	}
	g_native_mdir_n++
	g_native_mdir_xdg = if isnil(xdg) { '' } else { unsafe { cstring_to_vstring(xdg) } }
	g_native_mdir_home = if isnil(home) { '' } else { unsafe { cstring_to_vstring(home) } }
	g_native_mdir = os.join_path(os.cache_dir(), 'cx-native', 'hb')
	g_native_mdir_set = true
	d := g_native_mdir
	g_native_mdir_mu.unlock()
	return d
}

// native_cstr_is: the C string P (nil: unset) holds the text of S
fn native_cstr_is(p &char, s string) bool {
	if isnil(p) {
		return s.len == 0
	}
	n := unsafe { C.strlen(p) }
	return int(n) == s.len && (s.len == 0 || unsafe { vmemcmp(p, s.str, s.len) } == 0)
}

const native_hex_digits = '0123456789abcdef'

// native_mark_path: <marks folder>/<K as 16 hex digits><SUFFIX> — the name
// main wrote by interpolation ('${k:016x}'), written in one buffer
fn native_mark_path(k u64, suffix string) string {
	dir := native_marks_dir()
	n := dir.len + 17 + suffix.len
	unsafe {
		b := malloc_noscan(n + 1)
		vmemcpy(b, dir.str, dir.len)
		b[dir.len] = os.path_separator[0]
		mut v := k
		for i := 15; i >= 0; i-- {
			b[dir.len + 1 + i] = native_hex_digits[int(v & 15)]
			v >>= 4
		}
		if suffix.len > 0 {
			vmemcpy(b + dir.len + 17, suffix.str, suffix.len)
		}
		b[n] = 0
		return tos(b, n)
	}
}

// native_hb_ident answers the identity the host-bound mark files a def under:
// its text hash, when it has one. A body with none — a [?fn] literal, a
// program's top-level form, a def of a module loaded pre-parsed — had 0 there,
// so its mark's key was its parameter shapes and the build's salt alone: one
// host-bound body marked EVERY such body of those shapes in every later
// process (the benchmark's json-codec `[?fn () [$json:parse $text]]` stopped
// par-map's body: 17 % more instructions until the cache was cleared,
// https://github.com/cx-home/cx-core-code/issues/472). Such a body is named
// by its own place and form: its name and arity, every node span (line,
// column, file) and the kinds, operators and names of its compiled tree — two
// bodies share it only when the same form stands at the same place. 0: no
// identity (no spans), and no mark is read or written for it.
fn native_hb_ident(cd &CompiledDef) u64 {
	if cd.shash != 0 {
		return cd.shash
	}
	if cd.spans.len < 2 || isnil(cd.root) {
		return 0
	}
	mut h := def_text_hash_add(u64(14695981039346656037), cd.sname)
	h = (h ^ u64(cd.nparam + 1)) * u64(1099511628211)
	h = (h ^ u64(cd.nslots + 1)) * u64(1099511628211)
	for c in cd.spans {
		h = (h ^ u64(u32(c.line))) * u64(1099511628211)
		h = (h ^ u64(u32(c.col))) * u64(1099511628211)
		h = (h ^ u64(u32(c.file))) * u64(1099511628211)
		h = (h ^ u64(if c.foreign { 2 } else { 1 })) * u64(1099511628211)
	}
	h = native_hb_tree(h, cd.root, 0)
	return if h == 0 { u64(1) } else { h }
}

fn native_hb_tree(h0 u64, n &CN, depth int) u64 {
	mut h := h0
	if isnil(n) || depth > 256 {
		return (h ^ u64(0x7f)) * u64(1099511628211)
	}
	h = (h ^ u64(u32(int(n.k)) + 1)) * u64(1099511628211)
	h = (h ^ u64(u32(int(n.op)) + 1)) * u64(1099511628211)
	h = def_text_hash_add(h, n.name)
	h = (h ^ u64(n.kids.len + 1)) * u64(1099511628211)
	for kid in n.kids {
		h = native_hb_tree(h, kid, depth + 1)
	}
	return h
}

fn native_hb_mark(shash u64, sig []&NTy, held bool) {
	path := native_hb_path(shash, sig, held)
	if os.exists(path) {
		return
	}
	os.mkdir_all(os.dir(path)) or { return }
	native_sweep_later()
	tmp := '${path}.${os.getpid()}'
	os.write_file(tmp, '') or { return }
	os.mv(tmp, path) or { os.rm(tmp) or {} }
}

// native_refmark_on: the cache's mark of a refusal other than host-bound
// (https://github.com/cx-home/cx-core-code/issues/473 S5); CX_NATIVE_REFMARK=0
// is the off arm
const native_refmark_on = os.getenv('CX_NATIVE_REFMARK') != '0'

// native_refmark_odef: no mark after the generation read another def
// (NGen.odef); CX_NATIVE_REFMARK_ODEF=0 is the measuring arm that marks such
// a refusal as before (https://github.com/cx-home/cx-core-code/issues/473:
// its cost on connector 75 at 3,000 records is read on one build)
const native_refmark_odef = os.getenv('CX_NATIVE_REFMARK_ODEF') != '0'

// native_refmark_env: the process's CX_ switches folded into a refusal mark's
// key. A switch can change what generation refuses (CX_MATCH_NO_FASTPATH
// refuses every match_, CX_NATIVE_HOSTBOUND=0 the host-bound rule), so a mark
// written under one set of switches is read only under the same set; trace
// and profile switches change no generation and are left out (a warm read
// under CX_NATIVE_TRACE=1 reads the marks of the run without it). A switch
// counted that changes nothing only costs a miss: one more generation.
const native_refmark_env = native_refmark_env_hash()

fn native_refmark_env_hash() u64 {
	mut ks := []string{}
	for k, v in os.environ() {
		if k.starts_with('CX_') && !k.contains('TRACE') && !k.contains('PROF') {
			ks << '${k}=${v}'
		}
	}
	ks.sort()
	return fnv1a.sum64_string(ks.join('\n'))
}

// native_refmark_build: the build a refusal mark is kept for. A release cx
// names its core commit in native_seed_salt; a dev build names none
// ('unknown'), so its executable's size and time stand for the build: a mark
// one build wrote never refuses a def for another (a newer generator may
// generate what an older one refused)
const native_refmark_build = native_refmark_build_hash()

fn native_refmark_build_hash() u64 {
	mut h := native_seed_salt ^ native_refmark_env
	if $d('cx_core_commit', 'unknown') == 'unknown' {
		exe := os.executable()
		h = fnv1a.sum64_string('${h:016x}|${os.file_size(exe)}|${os.file_last_mod_unix(exe)}')
	}
	return h
}

// native_rf_exe: the executable's size and time, for a def with no text
const native_rf_exe = native_rf_exe_hash()

fn native_rf_exe_hash() u64 {
	exe := os.executable()
	return fnv1a.sum64_string('${os.file_size(exe)}|${os.file_last_mod_unix(exe)}')
}

// native_rf_id: the def a refusal mark is kept for — the identity the
// host-bound mark files it under (native_hb_ident, cx-core-code#472): its text
// hash, or for a body with none (an embedded module's def, a [?fn] literal, a
// nested call's unit) its own place and compiled tree, so a mark is never
// shared by two bodies of one signature (connector 75's c--same-origin read
// c--in-words' 'for_ over o' mark, both (s, s), when the key was the
// signature's alone; design-core473b 15:37 ET 12-17: every unnamed unit of
// one signature shared one key). A body with no text hash is keyed also by
// the executable's size and time: its form came from the executable (an
// embedded module) or from a file the text hash does not name. 0 (no mark)
// for a body of no identity
fn native_rf_id(cd &CompiledDef) u64 {
	id := native_hb_ident(cd)
	if id == 0 || cd.shash != 0 {
		return id
	}
	k := id ^ native_rf_exe
	return if k == 0 { u64(1) } else { k }
}

// native_rf_path: the cache's mark that the def of text hash SHASH, signed on
// SIG, was refused at generation for a reason other than host-bound (a node
// the subset does not take: 'match_ on o', 'if_', 'for_ over o', a call it
// cannot type) by this build under these switches. Each such generation cost
// ~6 M instructions in every warm process — 10 of connector 75's 12 at 3,000
// records (+80 M over CX_NATIVE=0, https://github.com/cx-home/cx-core-code/issues/473
// S3). A file of its own beside the host-bound mark, keyed by the attempt's
// kind as that one is (HELD, cx-core-code#425); its text is the refusal's why.
// A held attempt's shapes tried differ when its arguments are held
// (native_gen_at's TAKES_HELD): THELD keys that too.
fn native_rf_path(shash u64, sig []&NTy, held bool, theld bool) string {
	k := ((shash ^ native_sig_hash(sig)) ^ native_refmark_build) * u64(1099511628211)
	return native_mark_path(k, if theld {
		'hrt'
	} else if held {
		'hr'
	} else {
		'r'
	})
}

fn native_rf_mark(shash u64, sig []&NTy, held bool, theld bool, why string) {
	path := native_rf_path(shash, sig, held, theld)
	if os.exists(path) {
		return
	}
	os.mkdir_all(os.dir(path)) or { return }
	native_sweep_later()
	tmp := '${path}.${os.getpid()}'
	os.write_file(tmp, why) or { return }
	os.mv(tmp, path) or { os.rm(tmp) or {} }
}

// native_rf_reasons: the refusals the cache keeps a mark of — the ones that
// read only the def's own tree and its signature's kinds (design-core473b
// 14:30 ET 12-17, https://github.com/cx-home/cx-core-code/issues/473). Any
// other reason keeps none: a call_d / call_l / call_e reason reads the
// callee (its effects, answer, parameters — a callee edited in another
// program, the caller's text unchanged), a host or free name reads what the
// scope binds it to, a noted answer and a [par] worker read the process, the
// effect rules (cx-private#2047 / #2055) a callee's effects
const native_rf_reasons = ['match_ on ', 'match_ of ', 'if_ ', 'for_ over ', 'for_ generator',
	'iter_ ', 'zip over ', 'str_ hole ', 'else_ over ', 'call_b ']

// native_rf_keeps: a refusal (WHY) the cache keeps a mark of: one of
// native_rf_reasons, and not a generation that waited on a noted answer
// (SWAIT: the def's own self call, native_refusal_waits) or was refused
// host-bound (HB: its own mark, native_hb_mark). A refusal inside an inlined
// callee names no reason here (native_gen_q: NGen.finl), and an iter_ over a
// def with no compiled form waits on the callee
fn native_rf_keeps(why string, swait bool, hb bool) bool {
	if why == '' || swait || hb || why.contains(' in a [par] worker')
		|| (why.starts_with('iter_ ') && why.ends_with(': no compiled def')) {
		return false
	}
	if why == 'if_' {
		return true
	}
	for r in native_rf_reasons {
		if why.starts_with(r) {
			return true
		}
	}
	return false
}

__global (
	// g_native_gen_why: the reason the last generation refused its def
	// (native_gen_q; read and cleared by native_unit_of, under g_native_mu)
	g_native_gen_why = ''
)

__global (
	g_ncprof      = map[string][]u64{}
	g_ncprof_hook = false
)

fn native_cprof_add(name string, conv u64, run u64, back u64, gives u64, rc int) {
	g_native_mu.lock()
	if !g_ncprof_hook {
		g_ncprof_hook = true
		at_exit(native_cprof_dump) or {}
	}
	if name !in g_ncprof {
		g_ncprof[name] = []u64{len: 6}
	}
	mut v := g_ncprof[name]
	v[0]++
	v[1] += conv
	v[2] += run
	v[3] += back
	v[4] += gives
	if rc != 0 {
		v[5]++
	}
	g_native_mu.unlock()
}

fn native_cprof_dump() {
	for k, v in g_ncprof {
		cm := f64(v[1]) / 1e6
		rm := f64(v[2]) / 1e6
		bm := f64(v[3]) / 1e6
		eprintln('[ncall-prof ${k} calls=${v[0]} conv-ms=${cm:.2f} run-ms=${rm:.2f} back-ms=${bm:.2f} gives=${v[4]} bails=${v[5]}]')
	}
}

fn native_hprof_add(h &NHost, slot int, ns u64) {
	if !g_nhprof_hook {
		g_nhprof_hook = true
		at_exit(native_hprof_dump) or {}
	}
	mut kinds := ''
	for t in h.tys {
		kinds += if isnil(t) { '?' } else { '${t.k}' + if t.k == .arr && !isnil(t.elem) { '<${t.elem.k}>' } else { '' } } + ','
	}
	key := '${h.kind} ${h.name} (${kinds}) -> ${h.rt.k}' + if h.rt.k == .arr && !isnil(h.rt.elem) { '<${h.rt.elem.k}>' } else { '' }
	if key !in g_nhprof {
		g_nhprof[key] = []u64{len: 12}
	}
	unsafe {
		g_nhprof[key][if slot < 12 { slot } else { 11 }] += ns
		if slot == 1 {
			g_nhprof[key][0]++
		}
	}
}

fn native_hprof_dump() {
	for k, v in g_nhprof {
		mut inn := u64(0)
		mut per := ''
		for i in 2 .. 12 {
			inn += v[i]
			if v[i] > 0 {
				am := f64(v[i]) / 1e6
				per += ' a${i - 2}=${am:.2f}'
			}
		}
		im := f64(inn) / 1e6
		om := f64(v[1]) / 1e6
		eprintln('[nhost-prof ${k} calls=${v[0]} in-ms=${im:.2f} out-ms=${om:.2f}${per}]')
	}
}

// native_pregive_on (https://github.com/cx-home/cx-platform-store/issues/99,
// lever LA): a 'pgive' site converts its collection once, where the [?let]
// binds it, and gives the node, so the 'eff' call that takes it answers it
// from the given map (CX_NATIVE_PREGIVE=0: off — the site converts nothing,
// the call converts as before). g_native_pregive_n counts the collections
// given; g_native_arr_conv_n / g_native_str_conv_n the arrays from_native
// built and the strings it copied (the test's reading).
const native_pregive_on = os.getenv('CX_NATIVE_PREGIVE') != '0'

__global (
	g_native_pregive_n  = u64(0)
	g_native_arr_conv_n = u64(0)
	g_native_str_conv_n = u64(0)
)

// native_host_pgive is a 'pgive' site (NGen.pgs): the collection in args[0],
// just bound, converted to its node and given by its address — once: a
// collection already given (an earlier site's, a host answer's) is not
// converted again. Only an address in the run's arena is given: a release
// to a mark forgets the entries of what it gives back (native_given_release),
// so the entry goes with the loop round whose arena held the collection and
// a later collection at the same address is never answered by it. The site
// never leaves the run (0, the answer 0).
fn native_host_pgive(mut hc NHostCtx, h &NHost, args &u64, n i64, out &u64) int {
	unsafe {
		*out = 0
	}
	if !native_pregive_on || n != 1 || h.tys.len != 1 || isnil(h.tys[0]) || h.tys[0].k != .arr
		|| isnil(hc.ni) {
		return 0
	}
	v := unsafe { args[0] }
	if v == 0 || !native_arena_holds(&hc.ni.arena, v) {
		return 0
	}
	if _ := hc.ni.given_of(v) {
		return 0
	}
	if native_hprof_on {
		pt0 := time.sys_mono_now()
		hc.ni.give(v, hc.ni.from_native(v, h.tys[0]))
		native_hprof_add(h, 1, 0)
		native_hprof_add(h, 2, time.sys_mono_now() - pt0)
	} else {
		hc.ni.give(v, hc.ni.from_native(v, h.tys[0]))
	}
	g_native_pregive_n++
	return 0
}

// native_arena_holds: native address K lies in one of the arena's chunks
fn native_arena_holds(a &NArena, k u64) bool {
	for i in 0 .. a.nchunks() {
		c := if i == 0 { a.first } else { a.chunks[i - 1] }
		base := c & ~u64(1)
		size := if c & 1 == 0 { u64(native_chunk) } else { u64(unsafe { *(&i64(voidptr(base))) }) }
		if k >= base && k < base + size {
			return true
		}
	}
	return false
}

// native_wlane_on: native_host_write answers (CX_NATIVE_WLANE=0: off, every
// site takes native_host_eff's general path)
const native_wlane_on = os.getenv('CX_NATIVE_WLANE') != '0'

// native_host_write is native_host_eff for a site that calls a def of two
// parameters with an opaque value and a string, when the def is a module
// forwarder of an io write verb (`[?def write-string … ($handle $s)
// [$io-write-string $handle $s]]`, write-line the same): the native is asked
// directly, as compiled_call_closure's forwarder arm asks it
// (forward_native_fast: the same conditions, fwd_fast_ok over the two
// arguments), with no node list made, the text read where native code built
// it (the native reads the bytes and keeps nothing) and the run's own env —
// the general path made a list, a copy of the text and a copy of the env for
// each call (https://github.com/cx-home/cx-private/issues/2052: fasta 25M
// writes 4.17 million lines). -1: not such a site or such a call, nothing was
// done and the general path answers (a replay held, --strict, a shadowed
// native, a native that declined: all the def's own path, as before).
fn native_host_write(mut hc NHostCtx, h &NHost, id int, args &u64, out &u64) int {
	t0 := h.tys[0]
	t1 := h.tys[1]
	if isnil(t0) || isnil(t1) || t0.k != .opq || (t1.k != .str && t1.k != .opq) || isnil(h.rt) {
		return -1
	}
	// a block a pack of this run wrote, read by nothing yet (NIn.px): the
	// write reads it where it lies and keeps nothing, so the block stays the
	// run's to take again (cx-private#2052); any other opaque value: the
	// general path
	bw := t1.k == .opq
	mut bnode := cx.Node{}
	if bw {
		v1 := unsafe { args[1] }
		if hc.ni.pkn() == 0 || v1 >= u64(hc.ni.opqs.len) {
			return -1
		}
		bnode = hc.ni.opqs[int(v1)]
		bp := native_pk_block(bnode)
		if isnil(bp) || bp !in hc.ni.px.f {
			return -1
		}
	}
	clp := native_site_closure(h)
	if isnil(clp) || clp.has_effects || clp.builtin_name != '' {
		return -1
	}
	fw := clp.fwd_native()
	if bw {
		if fw != 'io-write-bytes' {
			return -1
		}
	} else if fw != 'io-write-string' && fw != 'io-write-line' {
		return -1
	}
	if clp.partial_target().len > 0 || clp.operator_head() != '' || !isnil(eff_replay_held()) {
		return -1
	}
	v0 := unsafe { args[0] }
	if v0 >= u64(hc.ni.opqs.len) {
		return -1
	}
	mut buf := [2]cx.Node{}
	buf[0] = hc.ni.opqs[int(v0)]
	if bw {
		buf[1] = bnode
		if native_trace {
			native_tr('cx-native: packed bytes written where they lie')
		}
	} else {
		hdr := unsafe { &u64(voidptr(args[1])) }
		if isnil(hdr) {
			return -1
		}
		n := i64(unsafe { hdr[0] })
		if n < 0 || n > i64(max_i32) {
			return -1
		}
		// a text the call was given is its own node, as from_native answers it;
		// one native code built is read where it lies
		buf[1] = if gn := hc.ni.given_of(unsafe { args[1] }) {
			gn
		} else if n == 0 {
			cx.mk_string('')
		} else {
			cx.mk_string(unsafe { (&u8(voidptr(hdr[1]))).vstring_with_len(int(n)) })
		}
	}
	nodes := frame_nodes(unsafe { &buf[0] }, 2)
	mut env := unsafe { &MatchEnv(hc.env) }
	if native_lift_foreign() {
		return -1
	}
	g := C.cx_crun_guard()
	crun_lift_unlogged()
	if !fwd_fast_ok(clp, nodes, crun_no_labels, mut env) {
		C.cx_crun_set_guard(g)
		return -1
	}
	pl, pc := eval_pos_snapshot()
	if h.line > 0 {
		unsafe {
			mut slot := &cx_eval_pos
			slot.line = h.line
			slot.col = h.col
			slot.file = h.file
		}
	}
	so, sd, sk := native_site_enter(env, h.name, h.line, h.col)
	mut res := cx.Node{}
	mut got := false
	if r := forward_io_call(fw, nodes) {
		res = r
		got = true
	}
	native_site_leave(env, so, sd, sk)
	C.cx_crun_set_guard(g)
	eval_pos_leave(pl, pc)
	if !got {
		return -1
	}
	if !h.rd {
		hc.acted++
		hc.eat = id
	}
	return native_host_eff_answer(mut hc, h, res, out)
}

// ty_has_opq: the shape carries an opaque value somewhere — its native form is
// an index into ONE call's opaque list, so a conversion of it is never cached
// across calls (native_free_cached; cx-private#1968: a cached sequence of
// compiled regexes indexed the first call's list from a later one)
fn ty_has_opq(t &NTy) bool {
	if isnil(t) {
		return false
	}
	if t.k == .opq {
		return true
	}
	if !isnil(t.elem) && ty_has_opq(t.elem) {
		return true
	}
	for ft in t.fts {
		if ty_has_opq(ft) {
			return true
		}
	}
	return false
}

// native_returns_ty: the native shape a declared answer type names, for a host
// call site; none for a type the native value model does not take.
fn native_returns_ty(rt string) ?&NTy {
	match rt.trim_space() {
		'string' {
			return nty(.str)
		}
		'int' {
			return nty(.i64_)
		}
		'float' {
			return nty(.f64_)
		}
		'bool' {
			return nty(.bool_)
		}
		'element' {
			return nty(.opq)
		}
		'[sequence element]' {
			return &NTy{
				k:     .arr
				elem:  nty(.opq)
				array: false
			}
		}
		'[sequence string]' {
			return &NTy{
				k:     .arr
				elem:  nty(.str)
				array: false
			}
		}
		// any other declared answer (a map, a set, `any`, a union …) travels
		// opaque: the very node the call answered (cx-private#1976)
		else { return nty(.opq) }
	}
}

// native_fmt_float is ctx->fmtf: cx_format_float's bytes in the arena behind a
// cxs header {n, p}; nil when the arena is full (the call leaves for the
// compiled tree).
fn native_fmt_float(ap voidptr, v f64) voidptr {
	t := cx.cx_format_float(v)
	hdr := native_arena_alloc(ap, i64(16 + t.len))
	if isnil(hdr) {
		return unsafe { nil }
	}
	unsafe {
		d := &u8(hdr) + 16
		if t.len > 0 {
			vmemcpy(d, t.str, t.len)
		}
		mut h := &u64(hdr)
		h[0] = u64(t.len)
		h[1] = u64(voidptr(d))
	}
	return hdr
}

type NativeFn = fn (args &u64, out &u64, ctx &NativeCtx) int

fn native_pow(a f64, b f64) f64 {
	return math.pow(a, b)
}

fn native_sqrt(a f64) f64 {
	return math.sqrt(a)
}

// NArena is one call's working memory: chunks mapped from the system, all
// unmapped when the call's answer has been read back (cx-private#1934 lever
// 9: a freed malloc block stays resident in its zone, so a dropped phase's
// memory stayed under the next phase's peak — and macOS's large cache keeps
// a freed 1 MB block resident too, so a big chunk is mapped as well, its
// mapped size in a 16-byte header, and unmapped at its free). A self call whose answer holds no
// pointer releases the arena to the mark taken before it (cx-core-code#145:
// fannkuch-redux's recursive tally built k! rotated arrays in one arena, hit
// the arena's cap and answered BAIL at the top levels, so the work re-ran on
// the compiled tree). Released standard-size chunks wait in `spare` for the
// next allocation instead of going back to malloc, whose large-chunk lock
// the [par] workers otherwise queue on.
struct NArena {
mut:
	// cur and left come first and in this order: the generated C bumps them
	// itself (cxn_bump, cxn_alloc's inline path) and calls native_arena_alloc
	// only when the chunk is out of room — n-body's step made ~47 calls, half
	// its native time (cx-private#1934)
	cur  &u8 = unsafe { nil }
	left i64
	// step: the step garbage a [?loop] lets gather in this arena before a
	// [continue] gives it back (loop_compact reads it at the loop's entry,
	// third in the generated code's cxn_bump) — native_compact_bytes, and
	// native_worker_step in a [par] loop's worker's arena
	step i64 = native_compact_bytes
	// gives: the nodes given to this arena so far (NIn.give), fourth in the
	// generated code's cxn_bump — a self call that sets the bump back in the
	// open (native_rec_value_on (a)) does so only when none was given during
	// the call (a release would forget it, native_given_release)
	gives i64
	// first, then chunks: each chunk's address, its low bit set when it is
	// not the standard size (a mapping is page-aligned, so the bit is free;
	// a big chunk's first 16 bytes hold its mapped size, the bump starts
	// after them); the first chunk is held inline, so a call that needs one
	// chunk allocates no array (first == 0: none)
	first  u64
	chunks []u64
	spare  []voidptr
	total  i64
	// peak: the most the arena held at once (CX_NATIVE_TRACE names it for a
	// call that took more than one chunk, cx-private#1934)
	peak i64
	// gv: the call's given nodes (NIn.gv), keyed by the native address their
	// copy took in this arena — a release forgets those it gives back, so a
	// later allocation at the same address is never read back as that node
	gv voidptr
	// opqs: an impure def's run's opaque list (&NIn.opqs, cx-private#2047):
	// a mark notes its length (m[4]) and a release to the mark trims it back,
	// so a loop's per-round effect answers go with the round; a mark whose
	// m[4] the generated code sets to -1 (its values carry an opaque value
	// made after it) keeps the list. nocap: the arena takes no cap (Q2 (a))
	opqs  voidptr
	nocap bool
	// pkni: the run's NIn when it takes its packs' blocks again (NIn.pkon):
	// a release that trims the opaque list gives back the blocks it dropped
	pkni voidptr
	// reach: the most bytes of its chunks the arena has bumped through, read
	// at every release and at a worker's end under CX_NATIVE_TRACE only
	// (native_arena_reach) — a [par] worker's line names it
	reach i64
}

const native_chunk = i64(65536)

// native_big_header: the 16 bytes at the start of a big chunk (over the
// standard size) that hold its mapped size; the chunk's bump starts after
// them, 16-byte aligned like every arena allocation
const native_big_header = i64(16)

// a thread's kept chunks (cx_native_chunks.c): a call's first chunk comes
// from there and goes back there, not to malloc and free
#include "cx_native_chunks.c"

fn C.cxn_chunk_take() voidptr
fn C.cxn_chunk_give(p voidptr) int
fn C.cxn_chunks_flush(mode int) int
fn C.cxn_chunk_map(n usize) voidptr
fn C.cxn_chunk_unmap(p voidptr, n usize)
fn C.cxn_resident_bytes() i64
fn C.cxn_phys_bytes() i64
fn C.cxn_chunk_decommit(p voidptr, n usize)
fn C.cxn_page_bytes() i64

// builtin__vgc_malloc_noscan_opts: vgc's allocation of a block no scan reads,
// with no memset (zero_fill false) — builtin's own malloc_noscan_uninit, which
// the build does not keep; the same C unit, so its C name is callable — a
// str_answer_back buffer is written whole before anything reads it
fn C.builtin__vgc_malloc_noscan_opts(n usize, zero_fill bool) voidptr

// native_resident_bytes: the process's resident set now, in bytes (0 where
// the system does not say) — the test of a call's pages going back
pub fn native_resident_bytes() i64 {
	return C.cxn_resident_bytes()
}

fn native_arena_alloc(ap voidptr, n i64) voidptr {
	mut a := unsafe { &NArena(ap) }
	sz := (n + 15) & ~i64(15)
	if sz > a.left {
		csz := if sz > native_chunk { sz } else { native_chunk }
		if a.total + csz > native_arena_cap_bytes() && !a.nocap {
			return unsafe { nil }
		}
		mut p := unsafe { nil }
		if csz == native_chunk && a.spare.len > 0 {
			p = a.spare.pop()
		} else if csz == native_chunk {
			p = C.cxn_chunk_take()
			if isnil(p) {
				p = C.cxn_chunk_map(usize(csz))
			}
		} else {
			p = C.cxn_chunk_map(usize(csz + native_big_header))
		}
		if isnil(p) {
			return unsafe { nil }
		}
		c := u64(p) | u64(if csz == native_chunk { 0 } else { 1 })
		if a.first == 0 && a.chunks.len == 0 {
			a.first = c
		} else {
			a.chunks << c
		}
		a.total += csz
		if a.total > a.peak {
			a.peak = a.total
		}
		if csz == native_chunk {
			a.cur = unsafe { &u8(p) }
		} else {
			// the header holds the mapped size for the unmap
			unsafe {
				*(&i64(p)) = csz + native_big_header
				a.cur = &u8(p) + native_big_header
			}
		}
		a.left = csz
	}
	p := a.cur
	unsafe {
		a.cur = a.cur + sz
	}
	a.left -= sz
	return voidptr(p)
}

// nchunks: the chunks the arena holds, the inline first one included
fn (a &NArena) nchunks() int {
	return (if a.first != 0 { 1 } else { 0 }) + a.chunks.len
}

// native_arena_mark writes the arena's position into m[0..5]: the chunk
// count, the bump pointer, what is left in the chunk, the total, and an
// impure def's opaque list's length (-1: no list, cx-private#2047)
fn native_arena_mark(ap voidptr, m &i64) {
	a := unsafe { &NArena(ap) }
	unsafe {
		m[0] = i64(a.nchunks())
		m[1] = i64(voidptr(a.cur))
		m[2] = a.left
		m[3] = a.total
		m[4] = if isnil(a.opqs) { i64(-1) } else { i64((&[]cx.Node(a.opqs)).len) }
	}
}

// native_arena_reach notes how far the arena's bump has gone: its chunks'
// bytes less what the current one has left. The bump only grows between two
// releases, so the reads at every release and at the end see its high point.
fn native_arena_reach(mut a NArena) {
	r := a.total - a.left
	if r > a.reach {
		a.reach = r
	}
}

// native_arena_release gives back everything allocated since the mark m:
// the chunks taken after it go to `spare` (standard size) or back to the
// system (a big chunk, unmapped); an impure def's opaque list is trimmed
// back to the mark's length (m[4] >= 0, cx-private#2047)
fn native_arena_release(ap voidptr, m &i64) {
	mut a := unsafe { &NArena(ap) }
	if native_trace {
		native_arena_reach(mut a)
	}
	keep := int(unsafe { m[0] })
	ol := unsafe { m[4] }
	if !isnil(a.opqs) && ol >= 0 {
		mut ops := unsafe { &[]cx.Node(a.opqs) }
		if ol < ops.len {
			if !isnil(a.pkni) {
				mut pn := unsafe { &NIn(a.pkni) }
				pn.pk_before_drop(int(ol))
				ops.trim(int(ol))
				pn.pk_after_drop()
			} else {
				ops.trim(int(ol))
			}
			// the list is an NIn's (NArena.opqs is set to its field's address only): the sinks
			// it took in past the mark go with the values (NIn.sinks_drop)
			mut sn := unsafe { &NIn(voidptr(usize(a.opqs) - usize(__offsetof(NIn, opqs)))) }
			if !isnil(sn.gv) {
				sn.sinks_drop(int(ol))
			}
		}
	}
	if !isnil(a.gv) {
		native_given_release(mut a, keep, u64(unsafe { m[1] }))
	}
	for i := a.nchunks() - 1; i >= keep; i-- {
		c := if i == 0 { a.first } else { a.chunks[i - 1] }
		if c & 1 == 0 {
			a.spare << voidptr(c)
		} else {
			native_chunk_drop(c)
		}
	}
	if keep == 0 {
		a.first = 0
		a.chunks.trim(0)
	} else {
		a.chunks.trim(keep - 1)
	}
	unsafe {
		a.cur = &u8(voidptr(m[1]))
		a.left = m[2]
		a.total = m[3]
	}
}

// native_given_release forgets the given nodes whose native copies a release
// to the mark (KEEP chunks, bump pointer CUR) gives back: those in a chunk
// past the mark's, and those in the mark's chunk at or past CUR
// (cx-private#1934: a [par] map's par_map inside a native [?loop] was handed
// a stale vector — the loop's [continue] released the round's arrays, the
// next round's took the same addresses, and from_native answered the old
// given node for them). It allocates nothing
// (https://github.com/cx-home/cx-private/issues/2052): a fold releases at
// every round's end, and the released ranges' bounds and the list of nodes to
// forget were three arrays on the collector's heap at each — in a fold that
// allocates nothing else there no collection ran, and the heap grew by them
// alone (fasta 25,000,000: 0.86 MB of the built program's written pages). The
// ranges are read from the arena's chunks as it goes; the nodes to forget —
// none, nearly always — wait in a buffer on the stack, forgotten once the
// walk over the map ends, the walk repeated while a buffer fills.
fn native_given_release(mut a NArena, keep int, cur u64) {
	mut gv := unsafe { &NGiven(a.gv) }
	if gv.count() == 0 {
		return
	}
	n := a.nchunks()
	if keep >= n && cur == u64(voidptr(a.cur)) {
		return
	}
	for {
		mut drop := [32]u64{}
		mut nd := 0
		for i in 0 .. gv.n {
			k := gv.ik[i]
			if nd < drop.len && native_given_released(a, keep, cur, n, k) {
				drop[nd] = k
				nd++
			}
		}
		if !isnil(gv.m) && nd < drop.len {
			for k, _ in gv.m {
				if native_given_released(a, keep, cur, n, k) {
					drop[nd] = k
					nd++
					if nd == drop.len {
						break
					}
				}
			}
		}
		for j in 0 .. nd {
			native_given_forget(mut gv, drop[j])
		}
		if nd < drop.len {
			break
		}
	}
}

// native_given_released reports whether the native address K lies in what a
// release to the mark (KEEP chunks, bump pointer CUR) gives back of the
// arena's N chunks: a chunk past the mark's, or the mark's own chunk at or
// past CUR
fn native_given_released(a &NArena, keep int, cur u64, n int, k u64) bool {
	from := if keep > 0 { keep - 1 } else { 0 }
	for i in from .. n {
		c := if i == 0 { a.first } else { a.chunks[i - 1] }
		base := c & ~u64(1)
		size := if c & 1 == 0 { u64(native_chunk) } else { u64(unsafe { *(&i64(voidptr(base))) }) }
		if i >= keep {
			if k >= base && k < base + size {
				return true
			}
		} else if cur >= base && cur < base + size && k >= cur && k < base + size {
			return true
		}
	}
	return false
}

// native_given_forget forgets the given node at native address K. Its value
// slot is cleared first: V's map delete marks the entry deleted and zeroes the
// key, but leaves the value in the map's entry array (compacted only once half
// the entries are deleted, never at 32 or fewer), so the forgotten node — and
// the text it holds — stayed reachable to the collector until the call
// returned (https://github.com/cx-home/cx-private/issues/2052: reverse-complement
// at 25 MB marked 109 MB with or without the drops)
fn native_given_forget(mut gv NGiven, k u64) {
	for i in 0 .. gv.n {
		if gv.ik[i] == k {
			gv.n--
			gv.ik[i] = gv.ik[gv.n]
			gv.iv[i] = gv.iv[gv.n]
			gv.iv[gv.n] = cx.Node{}
			return
		}
	}
	if !isnil(gv.m) && k in *gv.m {
		unsafe {
			(*gv.m)[k] = cx.Node{}
		}
		gv.m.delete(k)
	}
}

// native_chunk_drop gives one chunk back: a standard chunk to the thread's
// cache, else to the system; a big chunk to the system, its mapped size
// read from its header
fn native_chunk_drop(c u64) {
	if c & 1 != 0 {
		base := voidptr(c & ~u64(1))
		n := unsafe { *(&i64(base)) }
		C.cxn_chunk_unmap(base, usize(n))
		return
	}
	if C.cxn_chunk_give(voidptr(c)) == 0 {
		C.cxn_chunk_unmap(voidptr(c), usize(native_chunk))
	}
}

fn (mut a NArena) free_all() {
	if a.first != 0 {
		native_chunk_drop(a.first)
		a.first = 0
	}
	for c in a.chunks {
		native_chunk_drop(c)
	}
	for p in a.spare {
		native_chunk_drop(u64(p))
	}
	a.chunks.clear()
	a.spare.clear()
	a.cur = unsafe { nil }
	a.left = 0
	a.total = 0
}

__global (
	g_native_mu    = sync.new_mutex()
	g_native_runs  u64
	// g_native_bg_collects: the collections native_build_bg ran after a
	// function it published (native_bg_cache_test.v reads it)
	g_native_bg_collects u64
	// cx-private#2089: the tcc builds in flight (native_load_x, from its
	// source written to its return), the program-ended flag the exit drain
	// sets, and whether the drain is registered with atexit
	g_native_inflight  u64
	g_native_exiting   u64
	g_native_drain_set u64
	// g_native_note_pause_ms: native_note_race_test.v's pause of a note
	// between the shape it read off the answer and the note's publish (0: none)
	g_native_note_pause_ms int
	// g_native_cc_later_pause_ms: native_cc_later_drain_test.v's pause of a
	// queue between the source's write and the job's (0: none)
	g_native_cc_later_pause_ms int
	// g_native_seeds: the noted answers generation read (callee name/arity
	// -> seed), written to the emit dir for the image; g_native_seed_in: the
	// image's seeds (cxn_aot_seeds), parsed once
	g_native_seeds   map[string]string
	g_native_seed_in map[string]string
	g_native_seed_read bool
	// g_native_tpools: each thread's free-name cache for the native calls no
	// host frame carries (cx-private#2007), by thread id
	g_native_tpools map[u64]&FramePool
	g_native_tpmu   = sync.new_mutex()
)

// native_thread_pool answers this thread's cache pool (its ncache only)
fn native_thread_pool() &FramePool {
	tid := cap_thread_id()
	g_native_tpmu.lock()
	p := g_native_tpools[tid] or {
		np := &FramePool{}
		g_native_tpools[tid] = np
		np
	}
	g_native_tpmu.unlock()
	return p
}

// ── ahead of time (cx-private#1934 s2b, RULED: S2A-1934) ─────────────────
//
// `cx build --native` links the functions a training run of the program
// generated into OUT. Each one was compiled with cxn_main renamed to
// cxn_<key>, where <key> is the same FNV-1a key native_load computes, and the
// linked table object defines cxn_aot_lookup (cx_native_aot.c holds the weak
// default every other cx binary has: it answers nil). native_load asks it
// first, so OUT runs those functions without the C compiler or the cache. A
// def whose arguments arrive with shapes the training run never saw generates
// a source whose key is not in the table and takes the normal path.
#include "cx_native_aot.c"

fn C.cxn_aot_lookup(key u64) voidptr

fn C.cxn_aot_seeds() &char

fn native_aot_find(key u64) ?voidptr {
	if key == 0 {
		return none // the table's marker, never a function
	}
	// a library resolved at run time is not the text the image was built
	// from: no unit of the image answers (native_module_note, cx-core-code#358)
	if g_native_aot_stale {
		return none
	}
	f := C.cxn_aot_lookup(key)
	if f == unsafe { nil } {
		return none
	}
	return f
}

// CX_NATIVE_EMIT=<dir> writes each generated source to <dir>/<key>.c as well
// (the training run of `cx build --native`)
const native_emit_dir = os.getenv('CX_NATIVE_EMIT')

// native_runs reports how many native calls answered in this process: each
// def's first compiled_runs_cap answers, exactly (native_count_answer).
pub fn native_runs() u64 {
	return C.atomic_load_u64(voidptr(&g_native_runs))
}

// The slot's state and counts are read and written by every [par] worker
// calling the def (cx-core-code#145), outside g_native_mu on the hot path:
// - the state is loaded and stored atomically, and a worker that reads 2
//   (ready) sees the function, signature and frees native_build and the
//   signing call stored before it (the store follows them, the load precedes
//   every read of them);
// - bails and answers are atomic adds: a plain ++ on two workers at once lost
//   one, and the demotion below is decided by the count the bail itself made.
fn native_state(cd &CompiledDef) int {
	return int(C.atomic_load_u32(voidptr(&cd.native.state)))
}

// native_declined: the backend refused this def for good (state 3) — native_try
// answers none at once and the call runs on the compiled tree (run_jsl_light)
fn native_declined(cd &CompiledDef) bool {
	return native_state(cd) == 3
}

fn native_state_set(cd &CompiledDef, st int) {
	C.atomic_store_u32(voidptr(&cd.native.state), u32(st))
}

// native_refuse_prefix keeps a prefix consumer's bounded [?for] (a hosted body
// whose clauses end in prefix_eval's [take k], for_prefix_bind) off the native
// tier: its native function converts each free collection it reads whole
// before its first item, so a prefix read of a held collection cost the whole
// collection — the compiled tree reads the k items it yields
// (cx-private#2049: conformance program-gap-326's [$first [$over $big]] built
// --native converted 3,000,000 items for one)
fn native_refuse_prefix(cd &CompiledDef) {
	native_state_set(cd, 3)
}

// native_build_wait_ms: how long a [par] worker waits for a def's native
// function being built before the compiled tree serves the call
// (cx-core-code#145): a def's library builds in well under a second; the
// bound is for a compiler that hangs
const native_build_wait_ms = i64(30000)

// native_wait_built waits, on a [par] worker, for cd's native function being
// built (state 1) and answers the state it read (cx-core-code#145). A worker
// that ran the compiled tree meanwhile allocated a rotated array per
// permutation of fannkuch-redux 11 while the library built: the collector's
// per-thread headroom rose to 16 MB and stayed for the run, 59 MB peak
// against 15.7 warm. Waiting costs the build's time once, which the cold run
// paid on the compiled tree anyway (3.78 s against 2.94 s warm). The main
// thread, and a thread of no [par], run as before: the compiled tree serves
// the call while the function builds.
fn native_wait_built(cd &CompiledDef) int {
	mut st := native_state(cd)
	if st != 1 || par_worker_token() == 0 {
		return st
	}
	start := time.ticks()
	for st == 1 && time.ticks() - start < native_build_wait_ms {
		time.sleep(time.millisecond)
		st = native_state(cd)
	}
	if native_trace {
		native_tr('cx-native: worker waited ${time.ticks() - start} ms for a build (state ${st})')
	}
	return st
}

// native_count_bail counts a bail of cd's native function and answers the
// count it made; a function past 16 bails that bails more than once per four
// compiled runs leaves the native path for good (state 3), once.
fn native_count_bail(cd &CompiledDef) u64 {
	b := C.atomic_fetch_add_u64(voidptr(&cd.native.bails), 1) + 1
	perf_note_refusal(.native) // [$perf:count]'s refusals-native (stdlib_perf.v)
	if b > 16 && b * 4 > C.atomic_load_u64(voidptr(&cd.runs)) {
		// bails more than it answers: the compiled tree serves it
		native_state_set(cd, 3)
	}
	return b
}

// native_count_answer counts a native answer of cd: its first
// compiled_runs_cap answers count into g_native_runs exactly; past them the
// count stands (no store to the shared line on every call, as compiled_runs_cap).
fn native_count_answer(cd &CompiledDef) {
	if C.atomic_load_u64(voidptr(&cd.native.answers)) < compiled_runs_cap
		&& C.atomic_fetch_add_u64(voidptr(&cd.native.answers), 1) < compiled_runs_cap {
		C.atomic_fetch_add_u64(voidptr(&g_native_runs), 1)
	}
}

// NativeSlot is a compiled def's native slot: state 0 untried, 1 building,
// 2 ready, 3 refused (outside the subset, or the build failed).
struct NativeSlot {
mut:
	state int
	sig   []&NTy
	frees []NFree
	res   &NTy = unsafe { nil }
	f     voidptr
	// tier: what built f — 1 the tcc build of the run-time tier
	// (cx-private#2050), 2 the optimizing compiler's or the image's, 3 the
	// optimizing build swapped in for tcc's while the process runs
	// (native_swap_in; f is then stored and read atomically)
	tier  int
	// ranopt: the trace named the first answer of the swapped-in build
	ranopt bool
	bails  u64
	// overs: the calls that converted an argument over native_arg_items_cap
	// (at most native_arg_overs of them, an atomic add like bails:
	// cx-private#1934 lever 7)
	overs u64
	// tsign: the training run tried to sign the def (native_train_sign_first):
	// the first run that finishes tries it, once (cx-core-code#311)
	tsign u32
	// answers: the native calls that answered, counted to compiled_runs_cap
	// (native_count_answer)
	answers u64
	// runs_traced: the free-name trace lines printed (CX_NATIVE_TRACE, the first three calls)
	runs_traced int
	// ran: the function answered a call natively (CX_NATIVE_TRACE prints it
	// once, by key: the source's hash, as `linked` names it)
	ran bool
	key u64
	// hnames: a hosted function's builtin and def call names (a frame
	// binding of one shadows it: the call leaves for the compiled tree)
	hnames []string
	// rhint: the shape of a compiled run's answer (the first one noted),
	// the type a self call takes while the function is generated
	rhint  &NTy = unsafe { nil }
	rtried bool
	// dtried / dseed: the on-disk cache was read for the def's learned
	// answer shape, and held one (native_disk_seed, change 15)
	dtried bool
	dseed  bool
	// asig: the argument kinds the def signed on (native_sig_hash), kept
	// with its shape; dsig: those a kept shape was signed on (0: none read);
	// dskip: a first call whose kinds were not those — the kept shape does
	// not sign the def before it is hot (cx-core-code#363)
	asig  u64
	dsig  u64
	dskip bool
	// lcnt: the parameters the body only counts or hands on, a bit each, bit
	// 63 set once read (native_count_only, cx-core-code#473 S1)
	lcnt u64
	// gtried / gseed: a held call signed the def at that call on a shape tried
	// there (native_gen_held, change 16) — tried once a process; signed on a
	// tried shape, which a bail forgets as it forgets a cache shape
	gtried bool
	gseed  bool
	// gheld / gdisk: the attempt native_unit_of is generating (held, disk
	// seed, or plain), named on the 'cx-native: unit' trace line with the
	// signature's hash (https://github.com/cx-home/cx-core-code/issues/425)
	gheld bool
	gdisk bool
	// swait: the last generation was refused only at the def's own self call
	// for want of a noted answer (native_refusal_waits, cx-core-code#311)
	swait bool
	// hosts: the function's host call sites (native_host_call), by index
	hosts []NHost
	// psites: the function's [par] map sites (native_par_worker), by index
	psites []&NParSite
}

// native_refusal_waits: a generation refused only at the def's own self call
// for want of a noted answer (WHY) leaves the def unsigned, its signing tried
// again (tsign cleared), while no answer is noted (cx-core-code#311): the run
// that tried the signing ended without a note of its own — exec_call_d_nested
// signs after exec_call_d_any, which notes only on the compiled run's path —
// and state 3 refused binary-trees' tree for good, so the image carried no
// tree/1 seed and OUT wrote no executable. Any other refusal, or this one once
// an answer is noted, is for good (false: the caller sets state 3). Under
// g_native_mu.
fn native_refusal_waits(mut cdm CompiledDef, why string) bool {
	if why == '' || !why.starts_with('self call ') || !why.ends_with(': no noted answer')
		|| !isnil(cdm.native.rhint) {
		return false
	}
	C.atomic_store_u32(voidptr(&cdm.native.tsign), 0)
	if native_trace {
		native_tr('cx-native: ${cdm.sname}/${cdm.nparam} waits for its noted answer (${why})')
	}
	return true
}

// native_mu answers g_native_mu, the native tier's lock (a test file of the
// module does not resolve the global: native_note_race_test.v)
fn native_mu() &sync.Mutex {
	return g_native_mu
}

// native_note records the shape of a compiled run's answer once: a def that
// calls itself is generated with its self calls typed by it, the generated
// function's own answer checked against it.
fn native_note(cd &CompiledDef, v cx.Node) {
	if cd.native.rtried || native_state(cd) != 0 {
		return
	}
	mut cdm := unsafe { &CompiledDef(cd) }
	// the answer's shape is read first and published with the tried mark in
	// one step under the lock (cx-private#2052): the mark set first and the
	// shape after it let a second [par] worker whose run ended meanwhile
	// return here at once and sign the def with no noted answer —
	// gen_self_call refused a recursive def for good ('refused at self call
	// tree: no noted answer'; binary-trees' --native-only build wrote no
	// executable, 1 of 10 on core main 0db52887). A note that returns leaves
	// the shape (or the no-shape mark) published.
	// a large collection is no hint worth its walk: native_ty keys every item
	// (fasta's draws answered 750,000 floats — 9% of the run, once)
	mut rh := unsafe { &NTy(nil) }
	mut noshape := false
	if !native_note_large(v) {
		if t := native_ty(v, 0) {
			rh = native_marked(t, v)
		} else {
			noshape = true
		}
	}
	if g_native_note_pause_ms > 0 {
		time.sleep(g_native_note_pause_ms * time.millisecond)
	}
	// published under the lock, as generation writes the field: a held
	// call's signing (native_gen_at) sets it to each shape it tries — nil
	// first — and puts its own back; a bail's forget sets it to nil. A note
	// published beside them was lost under the put-back, and its trace read
	// the field back as nil (cx-core-code#287: signal 11 in a [par] worker).
	// The first run's answer only, once: [par] workers finishing the def's
	// first runs together each read the shape, and the first to take the
	// lock publishes it (the note traced once, cx-private#2047's
	// native_noshape_seed red under the dev build). A def generated
	// meanwhile (state past 0) keeps the shape it was generated with:
	// native_build keeps that one in the cache.
	g_native_mu.lock()
	if cdm.native.rtried || native_state(cd) != 0 {
		g_native_mu.unlock()
		return
	}
	cdm.native.rtried = true
	cdm.native.rhint = rh
	g_native_mu.unlock()
	if native_trace {
		if noshape {
			// a named def (a module's, compile_def_if_pure_specs) says which
			native_tr('cx-native: note nparam ${cd.nparam}: no shape${if cd.sname != '' { ' (' + cd.sname + ')' } else { '' }}')
		} else if !isnil(rh) {
			native_tr('cx-native: note nparam ${cd.nparam} ${native_ty_seed(rh)}')
		}
	}
}

// native_note_items_max: native_note reads no hint off a collection longer
const native_note_items_max = 4096

// native_note_large: v, or a record's field, is a collection past
// native_note_items_max. A shaped record list answers its own row count: element() of a list in
// columns builds its records-as-maps twin (columns_value.v), which a size probe must never do.
fn native_note_large(v cx.Node) bool {
	if v.is_element() || v.is_array_node() {
		return native_note_items_len(v) > native_note_items_max
	}
	if v.is_map_node() {
		m := v.map_node()
		for i in 0 .. m.len() {
			e := unsafe { &m.entries()[i] }
			if (e.value.is_element() || e.value.is_array_node())
				&& native_note_items_len(e.value) > native_note_items_max {
				return true
			}
		}
	}
	return false
}

// native_note_items_len: an element's item count, a shaped record list's without its twin
fn native_note_items_len(v cx.Node) int {
	if v.is_array_node() {
		return v.array_items().len // cx-examples#249: the compact array value
	}
	if l := v.shaped_record_list() {
		return l.len()
	}
	return v.element().items.len
}

// native_marked answers a noted shape whose collections carry the form the
// value has (a sequence's element name), as a collection the function builds
// carries it.
fn native_marked(t &NTy, v cx.Node) &NTy {
	match t.k {
		.arr {
			items := for_plain_items(v) or { return t }
			el := if items.len > 0 { native_marked(t.elem, items[0]) } else { t.elem }
			return &NTy{
				k:     .arr
				elem:  el
				array: t.array
				mark:  if !t.array && v.is_element() { v.element_head().name } else { t.mark }
			}
		}
		.rec {
			if !v.is_map_node() {
				return t
			}
			m := v.map_node()
			mut fts := []&NTy{cap: t.fts.len}
			for i, ft in t.fts {
				fts << if i < m.len() { native_marked(ft, m.entries()[i].value) } else { ft }
			}
			return &NTy{
				k:    .rec
				keys: t.keys
				fts:  fts
			}
		}
		else {
			return t
		}
	}
}

// native_ty answers the shape of a value, or none outside the subset.
// native_lean_items: a map argument holding more values than this signs
// opaque when its def generates on that (native_lean_top)
const native_lean_items = i64(64)

// native_lean_on: CX_NATIVE_LEAN=0 is the off arm (every argument signs its
// full shape, as before https://github.com/cx-home/cx-core-code/issues/371)
const native_lean_on = os.getenv('CX_NATIVE_LEAN') != '0'

// native_lean_top — https://github.com/cx-home/cx-core-code/issues/371: the
// call's argument I signs opaque in the lean signature (native_sig_lean): a map
// argument (a record shape: a decoded document) of more than
// native_lean_items values. An array,
// tuple or tree argument keeps its shape: the native benchmarks' loops read
// those in place.
// A ready call converts every argument to its signed shape and gives each
// converted value (NIn.give) at every call, so a def that only hands a big
// collection on — to a host call, to another def, or back — paid for all of
// it each time: cx-platform/connector's c--is-map, c--items-of and
// c--http-continuation converted the decoded page (200 records) at each of
// their ~3,000 calls of a 500-page walk, 3.6 M values and a third of the
// walk's time with native on. Opaque, the call hands the very node on. A def
// whose body reads the collection natively does not generate on the opaque
// shape and signs on the full one (native_unit_of), as before.
// https://github.com/cx-home/cx-core-code/issues/473 (S1): an array or sequence
// argument of more than native_lean_items values is tried opaque too when the
// def's body only counts it (native_count_only: every read of its parameter is
// the one argument of a [$count] / [$arr-size], a builtin host site that reads
// the node's length) — cx-platform-connector's sync s--page-fast, three [$count]s,
// converted ~795 values at each of its calls to read two lengths (77,894 of
// connector#75's 137,623 given values at 12,000 records). A body that indexes
// or iterates the parameter keeps the full shape: the benchmarks' loops.
// https://github.com/cx-home/cx-core-code/issues/473 (S7b): decided from the
// argument's top node, not from its full shape. native_ty typed every item of
// the collection and the lean rule threw that type away — at each def's first
// hot call, the signing work of connector 75 at 3,000 records (pc473-p1a's S6
// profile). native_lean_top answers true exactly where the full shape is a
// record (a map of 1 to 64 string keys) or, for a parameter the body only
// counts, an array or sequence that is not a tree, and the values are more
// than native_lean_items: the slots the lean signature typed opaque before.
// An argument whose full shape is no such kind (a map past 64 keys, a list of
// mixed items) may be leaned too: its full shape is opaque as well, and
// native_unit_of reads that the two signatures agree.
fn native_lean_top(a cx.Node, i int, mut cdm CompiledDef) bool {
	if a.is_native_held() {
		return false
	}
	if a.is_map_node() {
		m := a.map_node()
		if m.len() == 0 || m.len() > 64 {
			return false
		}
		for k in 0 .. m.len() {
			e := unsafe { &m.entries()[k] }
			if e.key_type != .string_type || e.key_value.vkind != .string_kind
				|| e.decl_kind() != '' {
				return false
			}
		}
		return native_count_left(a, native_lean_items) < 0
	}
	if i >= 63 || !(a.is_array_node() || a.is_element()) {
		return false
	}
	if _ := a.shaped_record_list() {
		// native_ty types it opaque, and its items would build its twin
		return false
	}
	items := for_plain_items(a) or { return false }
	if items.len == 0 {
		return false
	}
	if native_is_array(a) && native_is_array(items[0]) && native_is_tree(a) {
		return false
	}
	return native_count_only(mut cdm, i) && native_count_left(a, native_lean_items) < 0
}

// native_count_only: every read of parameter I (its slot) in the def's body is
// the one argument of a [$count] / [$arr-size] (cx-core-code#473 S1). A pass of
// it to a def call keeps the full shape: the callee may read it in place —
// spectral-norm's ata hands its vector to times, whose [par] rows iterate it;
// opaque, ata's unit lost times' inlined loop (instructions 1.13x, box-p
// ten-program guard 15:11 ET 12-17). One walk of the compiled tree a def: the
// answer is kept in NativeSlot.lcnt as a bit per parameter, with bit 63 set
// once the walk is made (one 64-bit store, so a [par] worker reads it whole).
fn native_count_only(mut cdm CompiledDef, i int) bool {
	mut m := C.atomic_load_u64(voidptr(&cdm.native.lcnt))
	if m == 0 {
		m = u64(1) << 63
		// a destructuring parameter's names read the argument through the
		// walker's binding: such a def keeps its full shapes
		if !isnil(cdm.root) && cdm.bnames.len == 0 {
			for p in 0 .. cdm.nparam {
				if p < 63 && cn_count_only(cdm.root, p) {
					m |= u64(1) << p
				}
			}
		}
		C.atomic_store_u64(voidptr(&cdm.native.lcnt), m)
	}
	return m & (u64(1) << i) != 0
}

// cn_count_only: every read of SLOT below N is the one argument of a call_b
// [$count] / [$arr-size]; N holds no form whose reads this walk does not see (a
// comprehension, a fold, a loop, a match, a function, a path), so a read there
// keeps the full shape
fn cn_count_only(n &CN, slot int) bool {
	if isnil(n) {
		return true
	}
	match n.k {
		.local {
			return n.slot != slot
		}
		.call_b {
			if n.name in ['count', 'arr-size'] && n.kids.len == 1 && !isnil(n.kids[0])
				&& n.kids[0].k == .local && n.kids[0].slot == slot {
				return true
			}
		}
		.lit, .free, .op, .if_, .logic, .let_, .cast, .call_d {}
		else {
			return false
		}
	}
	if !isnil(n.fr) || !isnil(n.c.fbody) {
		return false
	}
	for kid in n.kids {
		if !cn_count_only(kid, slot) {
			return false
		}
	}
	return true
}

// native_count_left: BUDGET less the values `a` holds (a map's entries, an
// array's or element's items, and theirs), the walk stopping once it is
// below zero
fn native_count_left(a cx.Node, budget_ i64) i64 {
	mut budget := budget_
	if a.is_map_node() {
		m := a.map_node()
		budget -= i64(m.len())
		for i in 0 .. m.len() {
			if budget < 0 {
				return budget
			}
			e := unsafe { &m.entries()[i] }
			budget = native_count_left(e.value, budget)
		}
		return budget
	}
	if !a.is_array_node() && !a.is_element() {
		return budget
	}
	items := if a.is_array_node() { a.array_items() } else { a.element().items }
	budget -= i64(items.len)
	for it in items {
		if budget < 0 {
			return budget
		}
		budget = native_count_left(it, budget)
	}
	return budget
}

__global (
	// g_native_mdir_n: the marks folder resolved (a test's counter,
	// https://github.com/cx-home/cx-core-code/issues/473 S7a)
	g_native_mdir_n   = u64(0)
	// g_native_ty_n: native_ty calls while g_native_ty_probe is set (a test's
	// counter, https://github.com/cx-home/cx-core-code/issues/473 S7b)
	g_native_ty_probe = false
	g_native_ty_n     = u64(0)
)

fn native_ty(a cx.Node, depth int) ?&NTy {
	if g_native_ty_probe {
		g_native_ty_n++
	}
	if a.is_native_held() {
		// a held answer signs as the type it was built with (lever 8b)
		return native_held_of(a).t
	}
	if depth > 8 {
		return none
	}
	if a.is_scalar_node() {
		sn := a.scalar_node()
		if sn.data_type == cx.ScalarType.int_type && sn.value.is_int() {
			return nty(.i64_)
		}
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			return nty(.f64_)
		}
		if sn.data_type == cx.ScalarType.bool_type && sn.value.is_bool() {
			return nty(.bool_)
		}
		if sn.data_type == cx.ScalarType.string_type && sn.value.is_string() {
			return nty(.str)
		}
		return none
	}
	if a.is_map_node() {
		m := a.map_node()
		if m.len() == 0 || m.len() > 64 {
			return none
		}
		mut keys := []string{cap: m.len()}
		mut fts := []&NTy{cap: m.len()}
		for i in 0 .. m.len() {
			e := unsafe { &m.entries()[i] }
			if e.key_type != .string_type || e.key_value.vkind != .string_kind || e.decl_kind() != '' {
				return none
			}
			keys << e.key_value.string_value()
			fts << native_ty(e.value, depth + 1) or { nty(.opq) }
		}
		return &NTy{
			k:    .rec
			keys: keys
			fts:  fts
		}
	}
	if _ := a.shaped_record_list() {
		// a shaped record list (a list in columns, cx-core-data#76) is no native
		// argument: the compiled tree walks it in columns, and reading its items
		// here would build its records-as-maps twin (columns_value.v)
		return none
	}
	items := for_plain_items(a) or {
		// any other element (a compiled regex, a match, a table): opaque —
		// carried as the very node and handed to host calls (cx-private#1968);
		// an err is its own opaque shape (errv, cx-private#1963)
		if a.is_element() {
			return &NTy{
				k:    .opq
				errv: is_err_value(a)
			}
		}
		return none
	}
	if native_is_array(a) && native_is_tree(a) {
		return nty(.tree)
	}
	if items.len == 0 {
		return none
	}
	el := native_ty(items[0], depth + 1)?
	// the items after the first are compared with the first item's type by a comparison
	// that allocates nothing (https://github.com/cx-home/cx-core-code/issues/473 S7c: a type,
	// two lists and a key string a record, about 1.5 KB a record of a record list); at the
	// first item it does not tell the same, the rest are typed and keyed as before, so the
	// answer is the same in every case (native_ty_items_test.v)
	mut i := 1
	for i < items.len && native_ty_same(items[i], el, depth + 1) {
		i++
	}
	if i < items.len {
		ek := el.key()
		for j in i .. items.len {
			t := native_ty(items[j], depth + 1)?
			if t.key() != ek {
				return native_tup_ty(a, items, depth)
			}
		}
	}
	return &NTy{
		k:     .arr
		elem:  el
		array: native_is_array(a)
	}
}

// native_ty_same: native_ty(a, depth) answers a shape whose key() is t's — told with no
// allocation (https://github.com/cx-home/cx-core-code/issues/473 S7c). False also where the
// comparison cannot tell (a tree, a tuple, a field that might type none): the caller then
// types `a` itself. It reads `a` in native_ty's order, so true is never an answer native_ty
// would not give.
fn native_ty_same(a cx.Node, t &NTy, depth int) bool {
	if isnil(t) {
		return false
	}
	if a.is_native_held() {
		ht := native_held_of(a).t
		return !isnil(ht) && nty_key_eq(ht, t)
	}
	if depth > 8 {
		return false
	}
	if a.is_scalar_node() {
		sn := a.scalar_node()
		return match t.k {
			.i64_ { sn.data_type == cx.ScalarType.int_type && sn.value.is_int() }
			.f64_ { sn.data_type == cx.ScalarType.float_type && sn.value.is_float() }
			.bool_ { sn.data_type == cx.ScalarType.bool_type && sn.value.is_bool() }
			.str { sn.data_type == cx.ScalarType.string_type && sn.value.is_string() }
			else { false }
		}
	}
	if a.is_map_node() {
		if t.k != .rec {
			return false
		}
		m := a.map_node()
		n := m.len()
		if n == 0 || n > 64 || n != t.keys.len || n != t.fts.len {
			return false
		}
		es := m.entries()
		for i in 0 .. n {
			e := unsafe { &es[i] }
			if e.key_type != .string_type || e.key_value.vkind != .string_kind || e.decl_kind() != '' {
				return false
			}
			if e.key_value.string_value() != t.keys[i] {
				return false
			}
			ft := t.fts[i]
			if !native_ty_same(e.value, ft, depth + 1) && !native_ty_none_as_opq(e.value, ft, depth + 1) {
				return false
			}
		}
		return true
	}
	if _ := a.shaped_record_list() {
		return false
	}
	items := for_plain_items(a) or {
		// any other element is opaque, an err its own opaque shape (native_ty)
		return a.is_element() && t.k == .opq && !t.merr && t.errv == is_err_value(a)
	}
	if t.k != .arr || items.len == 0 {
		return false
	}
	isarr := native_is_array(a)
	if t.array != isarr {
		return false
	}
	if isarr {
		// an array is a tree when every item is one (native_is_tree): an item that is no
		// array tells it is not; an array of arrays is left to native_ty
		mut leaf := false
		for it in items {
			if !native_is_array(it) {
				leaf = true
				break
			}
		}
		if !leaf {
			return false
		}
	}
	for it in items {
		if !native_ty_same(it, t.elem, depth + 1) {
			return false
		}
	}
	return true
}

// native_ty_none_as_opq: a record field native_ty types none, which the record holds as a
// plain opaque value (key 'o') — told only where it is plain: a scalar of no native kind
// (a null), or a field past the depth rule
fn native_ty_none_as_opq(v cx.Node, ft &NTy, depth int) bool {
	if ft.k != .opq || ft.merr || ft.errv || v.is_native_held() {
		return false
	}
	if depth > 8 {
		return true
	}
	if v.is_scalar_node() {
		sn := v.scalar_node()
		return !((sn.data_type == cx.ScalarType.int_type && sn.value.is_int())
			|| (sn.data_type == cx.ScalarType.float_type && sn.value.is_float())
			|| (sn.data_type == cx.ScalarType.bool_type && sn.value.is_bool())
			|| (sn.data_type == cx.ScalarType.string_type && sn.value.is_string()))
	}
	return false
}

// nty_key_eq: a.key() == b.key(), read with no allocation
fn nty_key_eq(a &NTy, b &NTy) bool {
	if voidptr(a) == voidptr(b) {
		return true
	}
	if isnil(a) || isnil(b) || a.k != b.k {
		return false
	}
	match a.k {
		.rec {
			if a.keys.len != b.keys.len || a.fts.len != b.fts.len {
				return false
			}
			for i, k in a.keys {
				if k != b.keys[i] || !nty_key_eq(a.fts[i], b.fts[i]) {
					return false
				}
			}
			return true
		}
		.arr {
			return a.array == b.array && nty_key_eq(a.elem, b.elem)
		}
		.opq {
			return a.merr == b.merr && (a.merr || a.errv == b.errv)
		}
		.tup {
			if a.fts.len != b.fts.len {
				return false
			}
			for i, ft in a.fts {
				if !nty_key_eq(ft, b.fts[i]) {
					return false
				}
			}
			return true
		}
		else {
			return true
		}
	}
}

// native_is_tree: A is an array whose every item is a tree (the empty array
// is one) — walked iteratively, every node read once (cx-private#1963).
fn native_is_tree(a cx.Node) bool {
	mut stack := [a]
	for stack.len > 0 {
		n := stack.pop()
		if !native_is_array(n) {
			return false
		}
		items := for_plain_items(n) or { return false }
		for it in items {
			stack << it
		}
	}
	return true
}

// native_tup_ty answers the shape of a `(…)` literal's sequence of two to
// eight scalars and strings that do not share one shape (fasta's
// `(0.27e0, 'a')` rows, destructured by `[in ($p, $c) $rows]`); none for
// anything else.
fn native_tup_ty(a cx.Node, items []cx.Node, depth int) ?&NTy {
	if items.len < 2 || items.len > 8 || !a.is_element() || native_is_array(a) {
		return none
	}
	el := a.element()
	if (el.name != seq_marker_name && el.name != '') || el.attrs.len > 0 {
		return none
	}
	mut fts := []&NTy{cap: items.len}
	for it in items {
		t := native_ty(it, depth + 1)?
		if !t.scalar() && t.k != .str {
			return none
		}
		fts << t
	}
	return &NTy{
		k:   .tup
		fts: fts
	}
}

// native_seq_items: a collection's items as native code reads them —
// for_plain_items', or the memo of an eager iterator (every item computed,
// readable any number of times: the compiled tree's answer of a
// [?map … [par]], read as a sequence where the native code asked for one,
// cx-private#2046). A lazy or single-use iterator gives none: reading it
// would pull it. native_ty still types an iterator argument opaque.
fn native_seq_items(a cx.Node) ?[]cx.Node {
	if a.is_iterator_node() {
		it := a.iterator_node()
		if it.exhausted && !it.single_use && it.memo_base == 0 {
			return it.memo
		}
		return none
	}
	return for_plain_items(a)
}

// native_is_array: the collection is an array (cxdm §2.5), not a sequence.
fn native_is_array(a cx.Node) bool {
	if _ := arr_pvec_of(a) {
		return true
	}
	if a.is_array_node() {
		return true
	}
	return a.is_element() && a.element_head().name == arr_marker_name
}

// NIn is one call's argument conversion: the arena and the nodes it was
// given, by the address their native copy took (answered back unchanged).
struct NIn {
mut:
	arena NArena
	// gv: the given nodes, made at the first one (a call whose arguments
	// are all scalars — sql-roundtrips' key-of — makes no map; a V map's
	// zero value allocates its tables)
	gv &NGiven = unsafe { nil }
	// cap: the collection items the arguments may carry into one call (0 =
	// no cap); items: those converted so far
	cap   i64
	items i64
	// opqs: the opaque record fields' nodes, by index
	opqs []cx.Node
	// the blocks this run's packs wrote (cx-private#2052, native_pack_reuse_on;
	// pkon: an impure def's run, whose opaque list is trimmed round by round).
	// pkf / pkfc: the blocks no host call has read but a write that keeps
	// nothing (native_host_write) and the list's own bookkeeping, and their
	// sizes — any other read of the value (from_native) takes its block out,
	// for the collector as before; pk: those the list no longer holds, for
	// the next pack; pkcand: the blocks a trim in progress drops; pkpeek > 0:
	// the read is the list's own bookkeeping
	// px: the rest, made at the run's first pack (NPk) — native_try_x's frame
	// holds every ready call's NIn, so the lists are not in it
	// (native_try_frame_test's bar, cx-private#2068)
	pkon   bool
	pkpeek int
	px     &NPk = unsafe { nil }
	// cg: the cached free-name conversions this call reads (their given
	// nodes answer a from_native of their addresses)
	cg []&NFreeCache
	// sink: a [par] worker's call image (https://github.com/cx-home/cx-private/issues/2119 F1,
	// native_sink_pack); slo / shi: the slots of the chunk it runs, sk: the packs it made there
	sink &NParSink = unsafe { nil }
	slo  i64
	shi  i64
	sk   i64
	// (the sinks this call's sink handles name are NOT a field here: NIn is a local of
	// native_try_x, and every field sits under every ready call — native_try_frame_test,
	// cx-private#2068; they are the call's own sink, number 0, then NGiven.sinks: sink_at)
}

// native_sink_tag marks an opaque value that is a sink row's handle, not an index in the opaque
// list (F1b, https://github.com/cx-home/cx-private/issues/2119): bit 62, then the sink's number
// in NIn.sinks (bits 32-61) and the row's slot (bits 0-31). Made by a worker's loop at its
// round's end (the 'opackh' site, NIn.opq_pack_held: the yield's word is the host's answer, so
// a row written in place is no value of the worker's list) and re-labelled at the join with the
// caller's number of the sink; a worker's value that views a slot (a loop generated before
// 'opackh') becomes a handle at the join (native_par_join_opqs). from_native reads a handle as
// the slot's view (sink_row).
const native_sink_tag = u64(1) << 62

@[inline]
fn native_sink_tagged(v u64) bool {
	return v >> 62 == 1
}

// native_sink_handle: the handle of SLOT of a call's sink number SID
@[inline]
fn native_sink_handle(sid int, slot i64) u64 {
	return native_sink_tag | (u64(sid) << 32) | (u64(slot) & 0xffffffff)
}

// sink_row_or_null: the row a sink handle V names, or null for any other value — the ONE call
// from_native and par_iter_items make for a word that is no index of the opaque list. Kept out
// of line (noinline): inlined, sink_row's option and the view it builds sat in from_native's
// frame at each of its reads, and through it under every ready call — native_try_x's frame
// read 0xca0 against the bar 0xc00 (native_try_frame_test, cx-private#2068)
@[noinline]
fn (ni &NIn) sink_row_or_null(v u64) cx.Node {
	return ni.sink_row(v) or { cx.mk_null() }
}

// sink_row: the row a sink handle V names — a value viewing its slot of the image; none for any
// other value (an index in the opaque list, a handle of no sink of this call)
@[noinline]
fn (ni &NIn) sink_row(v u64) ?cx.Node {
	if !native_sink_tagged(v) {
		return none
	}
	sid := int((v >> 32) & 0x3fffffff)
	slot := i64(v & 0xffffffff)
	s := ni.sink_at(sid)
	if isnil(s) {
		return none
	}
	p := C.atomic_load_ptr(unsafe { &s.img })
	if p == unsafe { nil } || s.len <= 0 || slot >= s.n {
		return none
	}
	return bytes_node_of_octets(unsafe { tos(&u8(p) + int(slot * s.len), int(s.len)) })
}

// opq_pack_held: an opaque-yield loop's round end (the 'opackh' host site, NGen.opq_pack_held)
// — the list goes back to L0 and the yield V (shape T) is put again at L0, the answer; a yield
// that is a row of one of this call's sinks (a sink handle already, or a value viewing a slot
// of the call's own image: a [par] worker's row written in place) is NOT put — its handle is
// the answer, and the list holds nothing for it (P7 list cut (a),
// https://github.com/cx-home/cx-private/issues/2119). CX_NATIVE_PAR_SINK=0: always the index.
fn (mut ni NIn) opq_pack_held(l0 int, v u64, t &NTy) u64 {
	mut h := u64(0)
	mut kept := cx.Node{}
	if native_sink_tagged(v) {
		// a handle stays one while its sink outlives this trim (sinks_drop); one of a sink
		// taken in since L0 is read as its row's value and put, like any value
		sid := int((v >> 32) & 0x3fffffff)
		s0 := ni.sink_at(sid)
		if !isnil(s0) && (s0.jbase < 0 || s0.jbase < l0) {
			h = v
		}
	}
	if h == 0 {
		ni.pkpeek++
		kept = ni.from_native(v, t)
		ni.pkpeek--
		if !native_sink_tagged(v) && !isnil(ni.sink) && native_par_sink_on() {
			slot := par_sink_slot_of(ni.sink, kept)
			if slot >= 0 {
				h = native_sink_handle(0, slot)
			}
		}
	}
	ni.pk_before_drop(l0)
	ni.opqs.trim(l0)
	if !isnil(ni.gv) {
		ni.sinks_drop(l0)
	}
	if h == 0 {
		ni.opqs << kept
	}
	ni.pk_after_drop()
	return if h != 0 { h } else { u64(l0) }
}

// sinks_drop: the opaque list was trimmed back to L0 — the sinks taken in at a join whose
// place in the list (NParSink.jbase, native_par_join_opqs) is gone leave the call's table,
// newest first; their images live on only through values that view them. A worker's own sink
// (jbase -1 until its caller's join) stays.
fn (mut ni NIn) sinks_drop(l0 int) {
	if isnil(ni.gv) {
		return
	}
	for ni.gv.sinks.len > 0 {
		s := ni.gv.sinks[ni.gv.sinks.len - 1]
		if s.jbase < 0 || s.jbase < l0 {
			break
		}
		ni.gv.sinks.delete_last()
	}
}

// sink_image_of_rows: the concat of a native collection V of opaque rows (shape T; a [par]
// map's) when its rows are, in order, the handles of every slot of ONE sink of this call whose image is the newest
// one published and not yet answered — the image itself, one block, nothing copied and no list
// made of the rows (P7 list cut (b), https://github.com/cx-home/cx-private/issues/2119; what
// par_sink_image_of answers from the rows' values). None for any other array: the rows are then
// read into a list and concatenated as before.
fn (ni &NIn) sink_image_of_rows(v u64, t &NTy) ?cx.Node {
	if !native_ty_opq_rows(t) || !native_par_sink_on() {
		return none
	}
	if _ := ni.given_of(v) {
		return none
	}
	hdr := unsafe { &u64(voidptr(v)) }
	n := i64(unsafe { hdr[0] })
	d := unsafe { &u64(voidptr(hdr[1])) }
	if n < 2 || isnil(d) || !native_sink_tagged(unsafe { d[0] }) {
		return none
	}
	sid := int((unsafe { d[0] } >> 32) & 0x3fffffff)
	s := ni.sink_at(sid)
	if isnil(s) {
		return none
	}
	p := C.atomic_load_ptr(unsafe { &s.img })
	if p == unsafe { nil } || s.len <= 0 || s.n != n {
		return none
	}
	for i in 0 .. n {
		if unsafe { d[i] } != native_sink_handle(sid, i) {
			return none
		}
	}
	rp := C.atomic_load_ptr(unsafe { &g_par_sink_last })
	if rp == unsafe { nil } {
		return none
	}
	img := unsafe { &ParSinkImg(rp) }
	if voidptr(img.p) != p || img.len != s.n * s.len {
		return none
	}
	// the image is the answer's now (a second concat of the same rows copies)
	C.atomic_store_ptr(unsafe { &g_par_sink_last }, unsafe { nil })
	g_par_sink_answers++
	return bytes_node_of_octets(unsafe { tos(&u8(p), int(img.len)) })
}

// sinks_n: how many sinks this call's handles can name — its own (a worker's, number 0), then
// those it took in at its joins
@[inline]
fn (ni &NIn) sinks_n() int {
	return (if isnil(ni.sink) { 0 } else { 1 }) + if isnil(ni.gv) { 0 } else { ni.gv.sinks.len }
}

// sink_at: the sink number SID of this call; nil past its sinks
fn (ni &NIn) sink_at(sid int) &NParSink {
	mut k := sid
	if !isnil(ni.sink) {
		if k == 0 {
			return ni.sink
		}
		k--
	}
	if isnil(ni.gv) || k < 0 || k >= ni.gv.sinks.len {
		return unsafe { nil }
	}
	return ni.gv.sinks[k]
}

// sinks_all: the call's sinks by number (a worker's, for its caller's join)
fn (ni &NIn) sinks_all() []&NParSink {
	mut r := []&NParSink{cap: ni.sinks_n()}
	if !isnil(ni.sink) {
		r << ni.sink
	}
	if !isnil(ni.gv) {
		r << ni.gv.sinks
	}
	return r
}

// sink_id: S's number in this call's sinks (taken in at its first handle); -1 past the numbers a
// handle holds
fn (mut ni NIn) sink_id(s &NParSink) int {
	own := if isnil(ni.sink) { 0 } else { 1 }
	if own == 1 && voidptr(s) == voidptr(ni.sink) {
		return 0
	}
	if isnil(ni.gv) {
		ni.gv = &NGiven{}
		ni.arena.gv = voidptr(ni.gv)
	}
	for i, x in ni.gv.sinks {
		if voidptr(x) == voidptr(s) {
			return own + i
		}
	}
	if own + ni.gv.sinks.len >= 0x3fffffff {
		return -1
	}
	ni.gv.sinks << s
	return own + ni.gv.sinks.len - 1
}

// NPk is a run's pack state (NIn.px; cx-private#2052): pk the blocks given
// back, f / fc the noted blocks and their sizes, cand the blocks a trim in
// progress drops, who the host site reading (CX_NATIVE_TRACE names it for a
// packed value host code read)
struct NPk {
mut:
	pk   PackBlocks
	f    []voidptr
	fc   []int
	cand []voidptr
	who  string
}

// pkn: the blocks the run notes (0: none, or no pack yet)
@[inline]
fn (ni &NIn) pkn() int {
	return if isnil(ni.px) { 0 } else { ni.px.f.len }
}

// the shared empty lists a ready call's NIn starts with (native_try_x)
const native_no_u64s = []u64{}
const native_no_ptrs = []voidptr{}
const native_no_nodes = []cx.Node{}
const native_no_caches = []&NFreeCache{}
// and the ones its host context (NHostCtx) starts with
const native_no_hosts = []NHost{}
const native_no_psites = []&NParSite{}
const native_no_i64s = []i64{}

// NGiven holds a call's given nodes by the address their native copy took
struct NGiven {
mut:
	// the first native_given_inline entries sit inline (ik / iv, n of them);
	// the map is made at the next (EXPERIMENT #371: a call that gives one or
	// two values made a V map each)
	ik [4]u64
	iv [4]cx.Node
	n  int
	m  &map[u64]cx.Node = unsafe { nil }
	// sinks: the sinks the call took in at its [par] joins (F1b, native_par_join_opqs), in
	// the order taken — numbered after the call's own sink (NIn.sink, a worker's), which is
	// number 0 when it has one (NIn.sink_at / sink_id)
	sinks []&NParSink
}

// give notes node a as the one native address k was converted from
fn (gv &NGiven) count() int {
	return gv.n + if isnil(gv.m) { 0 } else { gv.m.len }
}

fn (mut gv NGiven) put(k u64, a cx.Node) {
	for i in 0 .. gv.n {
		if gv.ik[i] == k {
			gv.iv[i] = a
			return
		}
	}
	if !isnil(gv.m) && k in *gv.m {
		unsafe {
			(*gv.m)[k] = a
		}
		return
	}
	if gv.n < 4 {
		gv.ik[gv.n] = k
		gv.iv[gv.n] = a
		gv.n++
		return
	}
	if isnil(gv.m) {
		gv.m = &map[u64]cx.Node{}
	}
	unsafe {
		(*gv.m)[k] = a
	}
}

fn (mut ni NIn) give(k u64, a cx.Node) {
	if isnil(ni.gv) {
		ni.gv = &NGiven{}
		ni.arena.gv = voidptr(ni.gv)
	}
	ni.gv.put(k, a)
	ni.arena.gives++
}

// given_of: the node a native address was converted from — this call's, or
// a cached free name's
// (the tables are read in place: a miss of `if g := m[v]` makes an error
// value on the heap, and a string made in the call's arena misses every table
// — cx-private#2052: fasta's 4.17 million written lines, 3 % of the run here)
// par_iter_items: the items of a bare [par] map's native array V of opaque values (shape T,
// nty_par_map_seq) as a fresh list — what from_native's eager iterator holds as its memo, read
// once; none for any other shape, a given value, or packed values a read must note (from_native
// answers those)
fn (ni &NIn) par_iter_items(v u64, t &NTy) ?[]cx.Node {
	if isnil(t) || t.k != .arr || t.array || t.mark != native_par_iter_mark || isnil(t.elem)
		|| t.elem.k != .opq || !(ni.pkn() == 0 || ni.pkpeek != 0) {
		return none
	}
	if _ := ni.given_of(v) {
		return none
	}
	hdr := unsafe { &u64(voidptr(v)) }
	n := int(unsafe { hdr[0] })
	d := unsafe { &u64(voidptr(hdr[1])) }
	mut items := []cx.Node{len: n}
	g_native_arr_conv_n++
	nop := u64(ni.opqs.len)
	for i in 0 .. n {
		v1 := unsafe { d[i] }
		items[i] = if v1 < nop { ni.opqs[int(v1)] } else { ni.sink_row_or_null(v1) }
	}
	return items
}

fn (ni &NIn) given_of(v u64) ?cx.Node {
	if !isnil(ni.gv) {
		for i in 0 .. ni.gv.n {
			if ni.gv.ik[i] == v {
				return ni.gv.iv[i]
			}
		}
		if !isnil(ni.gv.m) {
			p := unsafe { &cx.Node(ni.gv.m.value_ptr(v)) }
			if !isnil(p) {
				return *p
			}
		}
	}
	for c in ni.cg {
		p := unsafe { &cx.Node(c.given.value_ptr(v)) }
		if !isnil(p) {
			return *p
		}
	}
	return none
}

// native_free_cached (cx-private#1886): a free name's collection converted
// once per thread and def and kept on the frame pool while the name's value
// is the very element it was converted from (its address and item count;
// the cache holds the node, so its address is not reused while cached):
// fasta's hosted per-line fold read its 15-row table through the host frame
// and converted it (31 arena copies) on every one of the 417,000 lines.
// An entry a running call reads (busy) is never replaced: a nested call of
// the same def with another value converts into its own arena, uncached
// (cx-core-code#173: list-ops' [$lit [[1, 2], [3], [], [4, 5, 6]]] — lit's
// native [?for] called lit back through the host for each item, the inner
// call's miss freed the arena the outer loop was reading, and the outer loop
// read the inner [] conversion's item count, 0, and stopped after it).
// The caller releases each entry it took (native_free_release).
fn native_free_cached(mut ni NIn, mut pool FramePool, key u64, fv cx.Node, t &NTy) ?u64 {
	// a record is kept by its map's address and entry count, as a
	// collection by its element's (cx-private#2009: json-codec's timed emit
	// lambda reads $parsed.last, and the record — the parsed document with
	// it — was converted on every one of its 100,000 calls)
	mut id := u64(0)
	mut n := i64(0)
	if fv.is_array_node() {
		// cx-examples#249: the compact array value, kept by its node as an element by its element
		// (array_id: an inline array has no ArrayNode, and array_node() of one is
		// a fresh view at every call — its address would name nothing)
		id = u64(fv.array_id())
		n = i64(fv.array_len())
	} else if fv.is_element() {
		el := fv.element()
		id = u64(voidptr(el))
		n = i64(el.items.len)
	} else {
		m := fv.map_node()
		id = u64(voidptr(m))
		n = i64(m.len())
	}
	// the lookup takes the or-form: an if-guard over a map miss builds an
	// option error and frees it explicitly at the guard's end (V's _v_free ->
	// vgc_free), and that free is where cx-core-code#246's signal 11 struck;
	// the or-form leaves the miss's error to the collector
	// a pool's table is a bare header until its first entry (FramePool.ncache)
	mut e0 := &NFreeCache(unsafe { nil })
	if pool.ncache.len > 0 {
		e0 = pool.ncache[key] or { unsafe { nil } }
	}
	if !isnil(e0) {
		mut e := unsafe { e0 }
		if e.id == id && e.n == n {
			e.busy++
			ni.cg << e
			return e.val
		}
		if e.busy > 0 {
			if native_trace {
				native_tr('cx-native: free cache held by a running call (id ${e.id}, n ${e.n}); converting ${id} uncached')
			}
			v := ni.to_native(fv, t) or { return none }
			return v
		}
		if native_trace {
			native_tr('cx-native: free cache miss (id ${e.id} -> ${id}, n ${e.n} -> ${n})')
		}
	} else if native_trace {
		native_tr('cx-native: free cache first conversion (key ${key}, n ${n})')
	}
	mut ci := NIn{}
	v := ci.to_native(fv, t) or {
		ci.arena.free_all()
		return none
	}
	if pool.ncache.len == 0 {
		pool.ncache = map[u64]&NFreeCache{}
	}
	mut e := pool.ncache[key] or {
		ne := &NFreeCache{}
		pool.ncache[key] = ne
		ne
	}
	if !isnil(e.arena) {
		mut old := unsafe { &NArena(e.arena) }
		old.free_all()
	}
	na := &NArena{
		first:  ci.arena.first
		chunks: ci.arena.chunks
		spare:  ci.arena.spare
		cur:    ci.arena.cur
		left:   ci.arena.left
		total:  ci.arena.total
	}
	e.arena = voidptr(na)
	if !isnil(ci.gv) {
		mut g := map[u64]cx.Node{}
		if !isnil(ci.gv.m) {
			g = unsafe { (*ci.gv.m).move() }
		}
		for i in 0 .. ci.gv.n {
			g[ci.gv.ik[i]] = ci.gv.iv[i]
		}
		e.given = g.move()
	} else {
		e.given = map[u64]cx.Node{}
	}
	e.id = id
	e.n = n
	e.val = v
	e.busy++
	ni.cg << e
	return v
}

// native_free_release: the call is over — the cached conversions it read may
// be replaced again
fn native_free_release(mut ni NIn) {
	for c in ni.cg {
		mut e := unsafe { c }
		e.busy--
	}
}

// native_arg_items_cap: a call whose arguments carry more collection items
// than this runs on the compiled tree. Every native call copies its
// arguments in and its answer out, so a fold whose accumulator is a growing
// collection ([$array:join ($acc, …)] over 200,000 steps) would copy it
// whole at every step — quadratic where the compiled tree's persistent
// vector step is O(log32 n). A free name's value (a lambda's captured
// vector, spectral-norm's u) is not capped: it is read, not threaded.
const native_arg_items_cap = i64(4096)

// native_arg_overs: a def converts an argument over native_arg_items_cap in
// at most this many times (NativeSlot.overs), with the cap raised to
// native_arg_items_max for that call — a call made once with a large value
// (binary-trees' `[$check $long-lived]` over the 2^17-node tree) converts it
// linearly and walks it natively, where it walked the walker nodes; a fold's
// step over a growing accumulator loses at most sixteen copies, bounded and
// linear (performance_budget.md §6, cx-private#1934 lever 7). The raised
// cap stays above zero: a persistent vector is declined as before, and the
// arena's own cap holds.
const native_arg_overs = u64(16)
const native_arg_items_max = i64(1) << 40

// native_args_over_cap: an argument is a collection of more than
// native_arg_items_cap scalars of one type (native_ty signs it a
// collection, which the ready call's to_native declines on the item cap) --
// its signature is not worth
// native_ty's walk, which keys every item. The items are read without
// allocating; any other argument (a persistent vector too: reading it as an
// element materializes it) is signed as before.
fn native_args_over_cap(args []cx.Node) bool {
	for a in args {
		if !a.is_element() && !a.is_array_node() {
			continue
		}
		if _ := arr_pvec_of(a) {
			continue
		}
		if _ := a.shaped_record_list() {
			continue // its records are maps, never one scalar type; element() builds its twin
		}
		items := if a.is_array_node() { a.array_items() } else { a.element().items }
		if i64(items.len) <= native_arg_items_cap || !items[0].is_scalar_node() {
			continue
		}
		dt := items[0].scalar_node().data_type
		if dt !in [cx.ScalarType.int_type, .float_type, .bool_type, .string_type] {
			continue
		}
		mut one := true
		for it in items {
			if !it.is_scalar_node() || it.scalar_node().data_type != dt {
				one = false
				break
			}
		}
		if one {
			return true
		}
	}
	return false
}

// to_native writes a value of shape t into an 8-byte slot; none when the
// value does not have the shape.
// native_scalar_bits converts a scalar node of kind t (i64, f64, bool) to
// its native slot, none when the node is not that scalar: the scalar arms of
// to_native, which a scalar free name's noted value (NFree.kv) shares.
@[inline]
fn native_scalar_bits(a cx.Node, t &NTy) ?u64 {
	match t.k {
		.i64_ {
			if !a.is_scalar_node() {
				return none
			}
			sn := a.scalar_node()
			if sn.data_type != cx.ScalarType.int_type || !sn.value.is_int() {
				return none
			}
			return u64(sn.value.int_value())
		}
		.f64_ {
			if !a.is_scalar_node() {
				return none
			}
			sn := a.scalar_node()
			if sn.data_type != cx.ScalarType.float_type || !sn.value.is_float() {
				return none
			}
			return math.f64_bits(sn.value.float_value())
		}
		.bool_ {
			if !a.is_scalar_node() {
				return none
			}
			sn := a.scalar_node()
			if sn.data_type != cx.ScalarType.bool_type || !sn.value.is_bool() {
				return none
			}
			return if sn.value.bool_value() { u64(1) } else { u64(0) }
		}
		else {
			return none
		}
	}
}

fn (mut ni NIn) to_native(a cx.Node, t &NTy) ?u64 {
	if a.is_native_held() {
		// a held tree answer (lever 8b) goes to a callee of the same type by
		// its handle: no copy, no item cap; any other type forces it first
		hd := native_held_of(a)
		if t.k == .tree && hd.t.k == .tree && !hd.freed {
			if native_trace {
				native_tr('cx-native: held tree taken by handle')
			}
			return hd.root
		}
		return ni.to_native(a.force_held(), t)
	}
	match t.k {
		.i64_, .f64_, .bool_ {
			return native_scalar_bits(a, t)
		}
		.rec {
			if !a.is_map_node() {
				return none
			}
			m := a.map_node()
			if m.len() != t.keys.len {
				return none
			}
			p := unsafe { &u64(native_arena_alloc(&ni.arena, i64(8 * t.keys.len))) }
			if isnil(p) {
				return none
			}
			for i in 0 .. m.len() {
				e := unsafe { &m.entries()[i] }
				if e.key_type != .string_type || e.key_value.vkind != .string_kind
					|| e.decl_kind() != '' || e.key_value.string_value() != t.keys[i] {
					return none
				}
				v := ni.to_native(e.value, t.fts[i])?
				unsafe {
					p[i] = v
				}
			}
			ni.give(u64(voidptr(p)), a)
			return u64(voidptr(p))
		}
		.arr {
			// a persistent vector argument (cxdm §2.5a) keeps the call on the
			// compiled tree: the native answer is a flat array, and a fold
			// threading the vector relies on its O(log32 n) steps (asked
			// first: reading a vector as an element materializes it)
			if ni.cap > 0 {
				if _ := arr_pvec_of(a) {
					return none
				}
			}
			if native_is_array(a) != t.array {
				return none
			}
			if ni.cap > 0 {
				// the length first, without materializing the items
				mut n := i64(-1)
				if a.is_element() {
					n = i64(a.element().items.len)
				} else if a.is_array_node() {
					n = i64(a.array_items().len)
				}
				if n >= 0 && ni.items + n > ni.cap {
					return none
				}
			}
			items := native_seq_items(a) or { return none }
			if ni.cap > 0 {
				ni.items += i64(items.len)
				if ni.items > ni.cap {
					return none
				}
			}
			hdr := unsafe { &u64(native_arena_alloc(&ni.arena, 16)) }
			if isnil(hdr) {
				return none
			}
			d := if items.len > 0 {
				unsafe { &u64(native_arena_alloc(&ni.arena, i64(8 * items.len))) }
			} else {
				unsafe { &u64(nil) }
			}
			if items.len > 0 && isnil(d) {
				return none
			}
			if t.elem.k == .str && items.len > 0 {
				// a collection of strings: the headers in one block, and no
				// item noted as given — a string read back is an equal one
				// (cx-private#2005: k-nucleotide's lambda read its 500,000
				// letters, a map insert each)
				sh := unsafe { &u64(native_arena_alloc(&ni.arena, i64(16 * items.len))) }
				if isnil(sh) {
					return none
				}
				for i, it in items {
					if !it.is_scalar_node() {
						return none
					}
					sn := it.scalar_node()
					if sn.data_type != cx.ScalarType.string_type || !sn.value.is_string() {
						return none
					}
					sv := sn.value.string_value()
					unsafe {
						sh[2 * i] = u64(sv.len)
						sh[2 * i + 1] = u64(voidptr(sv.str))
						d[i] = u64(voidptr(&sh[2 * i]))
					}
				}
			} else {
				for i, it in items {
					v := ni.to_native(it, t.elem)?
					unsafe {
						d[i] = v
					}
				}
			}
			unsafe {
				hdr[0] = u64(items.len)
				hdr[1] = u64(voidptr(d))
			}
			ni.give(u64(voidptr(hdr)), a)
			return u64(voidptr(hdr))
		}
		.str {
			if !a.is_scalar_node() {
				return none
			}
			sn := a.scalar_node()
			if sn.data_type != cx.ScalarType.string_type || !sn.value.is_string() {
				return none
			}
			sv := sn.value.string_value()
			hdr := unsafe { &u64(native_arena_alloc(&ni.arena, 16)) }
			if isnil(hdr) {
				return none
			}
			unsafe {
				hdr[0] = u64(sv.len)
				hdr[1] = u64(voidptr(sv.str))
			}
			ni.give(u64(voidptr(hdr)), a)
			return u64(voidptr(hdr))
		}
		.opq {
			// an err travels only as the errv shape, and the errv shape only
			// carries an err: any other value declines the call; the merr
			// shape carries either (NTy.merr)
			if !t.merr && (a.is_element() && is_err_value(a)) != t.errv {
				return none
			}
			ni.opqs << a
			return u64(ni.opqs.len - 1)
		}
		.tree {
			// the root is the given node; its subtrees are copies (a tree's
			// value is its shape, so a subtree answered back is an equal one)
			v := ni.tree_to_native(a)?
			ni.give(v, a)
			return v
		}
		.tup {
			if !a.is_element() || native_is_array(a) {
				return none
			}
			el := a.element()
			if (el.name != seq_marker_name && el.name != '') || el.attrs.len > 0
				|| el.items.len != t.fts.len {
				return none
			}
			p := unsafe { &u64(native_arena_alloc(&ni.arena, i64(8 * t.fts.len))) }
			if isnil(p) {
				return none
			}
			for i, it in el.items {
				v := ni.to_native(it, t.fts[i])?
				unsafe {
					p[i] = v
				}
			}
			ni.give(u64(voidptr(p)), a)
			return u64(voidptr(p))
		}
		.never {
			return none
		}
	}
}

// tree_to_native copies a tree into the arena: a cxa per node, its items the
// subtrees' addresses (cx-private#1963); none when it is no tree or the
// arena or the item cap is spent.
fn (mut ni NIn) tree_to_native(a cx.Node) ?u64 {
	if !native_is_array(a) {
		return none
	}
	items := for_plain_items(a) or { return none }
	if ni.cap > 0 {
		ni.items += i64(items.len) + 1
		if ni.items > ni.cap {
			return none
		}
	}
	hdr := unsafe { &u64(native_arena_alloc(&ni.arena, 16)) }
	if isnil(hdr) {
		return none
	}
	d := if items.len > 0 {
		unsafe { &u64(native_arena_alloc(&ni.arena, i64(8 * items.len))) }
	} else {
		unsafe { &u64(nil) }
	}
	if items.len > 0 && isnil(d) {
		return none
	}
	for i, it in items {
		v := ni.tree_to_native(it)?
		unsafe {
			d[i] = v
		}
	}
	unsafe {
		hdr[0] = u64(items.len)
		hdr[1] = u64(voidptr(d))
	}
	return u64(voidptr(hdr))
}

// native_arr_back builds an array read back from native code: the shared
// empty array for no items, else an element naming the shared empty attrs
// (an Element literal that names no attrs allocates a block for them)
@[inline]
fn native_arr_back(name string, items []cx.Node) cx.Node {
	// cx-examples#249: an array reads back as the compact array value (the shared
	// empty one for no items), as the compiled tree builds it
	if name == arr_marker_name {
		return mk_arr_value(items)
	}
	return cx.mk_element(cx.Element{
		name:  name
		attrs: unsafe { crun_no_attrs }
		items: items
	})
}

// tree_from_native reads a native tree back as nested arrays.
fn (ni &NIn) tree_from_native(v u64) cx.Node {
	if g := ni.given_of(v) {
		return g
	}
	hdr := unsafe { &u64(voidptr(v)) }
	n := int(unsafe { hdr[0] })
	if n == 0 {
		return empty_arr_value
	}
	d := unsafe { &u64(voidptr(hdr[1])) }
	mut items := []cx.Node{len: n}
	for i in 0 .. n {
		items[i] = ni.tree_from_native(unsafe { d[i] })
	}
	return native_arr_back(arr_marker_name, items)
}

// from_native reads a slot of shape t back as a node: a given node by its
// address, a built record as the compiled tree's map literal, a built
// collection as its array or sequence element.
fn (ni &NIn) from_native(v u64, t &NTy) cx.Node {
	match t.k {
		.i64_ {
			return cx.mk_int(i64(v))
		}
		.f64_ {
			return cx.mk_float(math.f64_from_bits(v))
		}
		.bool_ {
			return cx.mk_bool(v != 0)
		}
		.rec {
			if g := ni.given_of(v) {
				return g
			}
			p := unsafe { &u64(voidptr(v)) }
			// cx-core-code#341: the record is built as the compiled tree's
			// literal builds it (exec_map_lit) — over the key list's shared
			// shape, its values in one block — so a field site's cache
			// (CN.phit) and CRun.fexpr's inline float read meet it as they
			// meet a record the tree built. A plain map here made every
			// read of a natively built record miss its site's shape and
			// scan the entries (prof-049: the float step 3.8x the
			// interpreter's once the builder's unit was in the cache).
			sh := crun_keys_shape(t.keys)
			if !isnil(sh) && sh.keys.len == t.keys.len {
				mut m := cx.mk_shaped_map_block(sh)
				vp := m.block_vals()
				mut plain := false
				for i in 0 .. t.keys.len {
					w := ni.from_native(unsafe { p[i] }, t.fts[i])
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
					return cx.mk_shaped_map_node(m)
				}
				mut pentries := []cx.MapEntry{cap: t.keys.len}
				for i, k in t.keys {
					pentries << cx.mk_entry(k, unsafe { vp[i] })
				}
				return cx.mk_map(pentries)
			}
			mut entries := []cx.MapEntry{cap: t.keys.len}
			for i, k in t.keys {
				entries << cx.mk_entry(k, ni.from_native(unsafe { p[i] }, t.fts[i]))
			}
			return cx.mk_map(entries)
		}
		.arr {
			if g := ni.given_of(v) {
				return g
			}
			hdr := unsafe { &u64(voidptr(v)) }
			n := int(unsafe { hdr[0] })
			d := unsafe { &u64(voidptr(hdr[1])) }
			if n == 0 && t.array {
				return empty_arr_value
			}
			mut items := []cx.Node{len: n}
			g_native_arr_conv_n++
			if t.elem.k == .str {
				g_native_str_conv_n += u64(n)
				ni.strs_from_native(d, mut items)
			} else if t.elem.k == .opq && (ni.pkn() == 0 || ni.pkpeek != 0) {
				// an array of opaque values: each item the list's node (a
				// packed value's read goes through from_native, below)
				nop := u64(ni.opqs.len)
				for i in 0 .. n {
					v1 := unsafe { d[i] }
					items[i] = if v1 < nop { ni.opqs[int(v1)] } else { ni.sink_row_or_null(v1) }
				}
			} else {
				for i in 0 .. n {
					items[i] = ni.from_native(unsafe { d[i] }, t.elem)
				}
			}
			if !t.array && t.mark == native_par_iter_mark {
				return mk_eager_iterator(.iter_map, []cx.Node{}, items)
			}
			return native_arr_back(if t.array { arr_marker_name } else { t.mark }, items)
		}
		.str {
			if g := ni.given_of(v) {
				return g
			}
			hdr := unsafe { &u64(voidptr(v)) }
			n := int(unsafe { hdr[0] })
			if n == 0 {
				return cx.mk_string('')
			}
			// the bytes live in the call's arena: the answer is a copy
			return cx.mk_string(unsafe { (&u8(voidptr(hdr[1]))).vstring_with_len(n) }.clone())
		}
		.opq {
			if v >= u64(ni.opqs.len) {
				// F1b: a sink row's handle — the view of its slot; any other word is
				// never this call's opaque value: not reached by a value the
				// call made (ty_has_opq keeps them off the cross-call cache)
				return ni.sink_row_or_null(v)
			}
			if ni.pkn() > 0 && ni.pkpeek == 0 {
				// a read of a packed value by anything but the write that
				// keeps nothing: its block is the collector's from here
				unsafe {
					mut m := &NIn(ni)
					m.pk_read(ni.opqs[int(v)])
				}
			}
			return ni.opqs[int(v)]
		}
		.tree {
			return ni.tree_from_native(v)
		}
		.tup {
			if g := ni.given_of(v) {
				return g
			}
			p := unsafe { &u64(voidptr(v)) }
			mut items := []cx.Node{cap: t.fts.len}
			for i, ft in t.fts {
				items << ni.from_native(unsafe { p[i] }, ft)
			}
			return cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: items
			})
		}
		.never {
			return cx.mk_null()
		}
	}
}

// native_str_block: the most bytes one shared block of strings read back
// holds (strs_from_native) — a string the program keeps holds its block
const native_str_block = 4096

// strs_from_native reads an array's native strings D back into ITEMS (its
// length the array's): each a copy of its bytes (and a NUL) into a shared
// noscan block of at most native_str_block bytes — one allocation per block,
// not one per string, and no given_of probe per string
// (https://github.com/cx-home/cx-core-code/issues/324: w26.cx's put-docs read
// 10,000 aliases back per call, a probe and a clone each, where the walker's
// call takes the strings its loop built). A given string's node is the plain
// string scalar over the very bytes its header names (to_native's .str), so
// its copy is an equal value; a string longer than the block is probed and,
// given, answered as its node (no copy of a long text), else copied alone.
// The copies are marked literal (is_lit 1): a free of one is a no-op, the
// block is the collector's while any of them is held.
fn (ni &NIn) strs_from_native(d &u64, mut items []cx.Node) {
	mut blk := unsafe { &u8(nil) }
	mut left := 0
	for i in 0 .. items.len {
		v := unsafe { d[i] }
		hdr := unsafe { &u64(voidptr(v)) }
		n := int(unsafe { hdr[0] })
		if n == 0 {
			items[i] = cx.mk_string('')
			continue
		}
		need := n + 1
		mut p := unsafe { &u8(nil) }
		if need > native_str_block {
			if g := ni.given_of(v) {
				items[i] = g
				continue
			}
			p = unsafe { malloc_noscan(isize(need)) }
		} else {
			if need > left {
				blk = unsafe { malloc_noscan(isize(native_str_block)) }
				left = native_str_block
			}
			p = blk
			unsafe {
				blk = blk + need
			}
			left -= need
		}
		unsafe {
			vmemcpy(p, &u8(voidptr(hdr[1])), n)
			p[n] = 0
		}
		items[i] = cx.mk_string(unsafe { p.vstring_literal_with_len(n) })
	}
}

// NFree is a free name the native function reads, with the scope that
// binds it (an inlined callee's names are its own scope's).
struct NFree {
	ds   &Scope = unsafe { nil }
	name string
	cap  bool
	// frame: a walker-hosted run's name (compiled_loop_of / compiled_for_of):
	// the evaluating frame first, then the scope, as CRun.free_read reads it
	frame bool
mut:
	// kok: a scalar name of the defining scope (neither captured nor a
	// frame's), its native value kv noted when the function was signed at
	// the scope's write count kgen (Scope.gen): while ds.gen == kgen the
	// binding is the one noted and a call passes kv without the map lookup
	// and the conversion (cx-examples#302: key-of's [?const] rows, read on
	// each of its 200,000 calls)
	kok  bool
	kgen u64
	kv   u64
}

// native_free_value reads a free name's value as the compiled tree's .free
// does (the defining scope's bindings).
fn native_free_value(ds &Scope, name string) ?cx.Node {
	if isnil(ds) {
		return none
	}
	return ds.bindings[name] or { return none }
}

// native_free_read reads a free name at a call: a captured one from the
// call's captured bindings (a name the capture lacks is not this shape's —
// none), any other from its scope.
fn native_free_read(fr NFree, cap &map[string]cx.Node, host &MatchEnv) ?cx.Node {
	if fr.frame {
		if isnil(host) {
			return none
		}
		if v := host.bind_get(fr.name) {
			return v
		}
		return native_free_value(fr.ds, fr.name)
	}
	if fr.cap {
		if isnil(cap) {
			return none
		}
		pv := unsafe { cap.value_ptr(fr.name) }
		if isnil(pv) {
			return none
		}
		return unsafe { *pv }
	}
	if !isnil(cap) && cap.len > 0 && fr.name in *cap {
		// the capture shadows the scope's binding on this call
		return none
	}
	return native_free_value(fr.ds, fr.name)
}

// native_try runs the def natively when its slot is ready and the arguments
// have the signature's shapes; starts the build when it is hot. none: the
// caller runs the compiled tree.
fn native_try(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, cenv &MatchEnv) ?cx.Node {
	return native_try_x(cd, ds, cap, args, prog, unsafe { nil }, cenv, false)
}

// native_try_hosted is native_try for a walker-hosted run (a [?reduce], a
// [?loop] or a [?for] the walker meets, run_compiled_hosted): no arguments,
// its free names read from the evaluating frame, then the defining scope —
// and a builtin or def name the frame binds (shadowing the one the function
// was generated with) leaves the call to the compiled tree, which bails on it
// (cx-private#1836: fasta's per-line fold over its letters).
fn native_try_hosted(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	return native_try_x(cd, ds, unsafe { &map[string]cx.Node(nil) }, []cx.Node{}, env.state, &env, &env, false)
}

// NUnit is the unit a call signs with: its C source and native_gen's
// metadata, or (took) a record's, linked under the table key rk.
struct NUnit {
	src    string
	res    &NTy = unsafe { nil }
	frees  []NFree
	hnames []string
	hosts  []NHost
	psites []&NParSite
	rk     u64
	took   bool
}

// native_unit_of_rec answers the unit OUT links from REC (native_rec_take's
// parse for this call), each of its 'cn' sites (rec.clazy) given the lazy
// fill LZ. REC is this take's own parse — nothing else holds it
// (native_rec_take parses the record's line at every take) — so its host
// sites are the unit's, written in place: a copy of them was 45,944 bytes a
// unit at every start of reverse-complement (cx-core-code#268).
fn native_unit_of_rec(rec NRec, psites []&NParSite, lz &NParLazy) NUnit {
	mut hosts := unsafe { rec.hosts }
	for i in rec.clazy {
		hosts[i] = NHost{
			...hosts[i]
			clz: lz
		}
	}
	// a record's host sites get their gpass here: native_unit_of answers this
	// unit before its own native_hosts_gpass call, so a built program's effect
	// sites ('eff', 'bfn', 'fcomp', 'gdrop') went through native_host_call_g's
	// guards instead of straight to native_host_call_x (02a223444,
	// https://github.com/cx-home/cx-private/issues/2181)
	native_hosts_gpass(hosts)
	return NUnit{
		res:    rec.res
		frees:  rec.frees
		hnames: rec.hnames
		hosts:  hosts
		psites: psites
		rk:     rec.key
		took:   true
	}
}

// native_unit_of answers the unit a call signs with, under g_native_mu: OUT
// takes the unit's record when the training run wrote one for this call's
// identity and the table holds its key — the unit links without its C source
// generated (cx-private#2068, native_rec_notd_wasm32_emcc.v); otherwise the
// unit is generated, and the training run files its record. none: nothing
// generated, the lock let go and the def's state set as the cause asks.
// Kept out of native_try_x (noinline): its locals (the record, the identity,
// the record line) grew native_try_x's frame by 896 bytes, and that frame
// sits under every ready call's native code — n-body's 500,000-step loop
// read 20 % slower with it (cx-private#2068).
@[noinline]
fn native_unit_of(held bool, disk bool, leaned bool, cd &CompiledDef, mut cdm CompiledDef, ds &Scope, cap &map[string]cx.Node, mut sig []&NTy, prog &ProgramState, host &MatchEnv, args []cx.Node) ?NUnit {
	if native_aot && !held && !disk {
		if rec := native_rec_take(cd, ds, cap, host, sig, prog) {
			if rec.refused {
				// the training run refused this identity's unit for good:
				// declined here as there, nothing generated (cx-core-code#268)
				if native_trace {
					native_tr('cx-native: rec refused ${cd.sname}/${cd.nparam}')
				}
				native_state_set(cd, 3)
				g_native_mu.unlock()
				return none
			}
			if _ := native_aot_find(rec.key) {
				if native_trace {
					native_tr('cx-native: rec ${rec.key:016x}')
				}
				psites, lz := native_par_lazy_sites(rec, cd, ds, cap, sig, prog, host,
					native_args_held(args))
				return native_unit_of_rec(rec, psites, lz)
			}
			if native_trace {
				native_tr('cx-native: rec miss ${cd.sname}/${cd.nparam}: ${rec.key:016x} not in the table')
			}
		}
	}
	// the training run files the unit's record under the identity the
	// call had before generating (generation may note an answer)
	rid := if native_train && !held { native_rec_id(cd, cap, host, sig) or { '' } } else { '' }
	// the cache's host-bound mark is read before EVERY generation attempt of
	// the def — held, disk seed and plain — and written on every host-bound
	// refusal, keyed by the attempt's kind: a held attempt reads and writes
	// the held mark, a plain or disk one the plain mark
	// (https://github.com/cx-home/cx-core-code/issues/425: a held
	// first call read no mark and wrote none, so a host-bound def was
	// generated again in every process and then refused — flow saga 300, 14
	// of 47 units a warm process). Not under a training record or its held
	// attempt (native_train), and a built executable (native_aot) keeps no
	// mark: it writes nothing under the user's cache, and its table, not a cx
	// run's mark, says which of its defs are native (columnar_build_kernel_test).
	// The mark's key names the def by native_hb_ident: a body with no text
	// hash by its own place and compiled tree, and one with no identity at
	// all keeps no mark (https://github.com/cx-home/cx-core-code/issues/472)
	hbi := if native_hostbound_on && !g_native_hostbound_off && rid == '' && !native_aot
		&& !(native_train && held) {
		native_hb_ident(cd)
	} else {
		u64(0)
	}
	hbm := hbi != 0
	if hbm && (os.exists(native_hb_path(hbi, sig, held))
		|| (!native_train && os.exists(native_hb_path(hbi ^ native_hb_even, sig, held)))) {
		// host-bound for this build when a process generated it on this
		// signature: no generation, the compiled form runs it (cx-core-code#371)
		if native_trace {
			at := if held {
				' held'
			} else if disk {
				' disk'
			} else {
				''
			}
			native_tr('cx-native: refused ${cd.sname}/${cd.nparam}: host-bound (the cache\'s mark)${at}')
		}
		if held {
			// as a held attempt no shape generated for: tried once a process,
			// the def's state untouched (its plain attempt reads the mark)
			cdm.native.gtried = true
			g_native_mu.unlock()
			return none
		}
		if disk {
			// as a cache shape that does not generate (change 15): forgotten
			native_disk_seed_forget(mut cdm)
			g_native_mu.unlock()
			native_disk_seed_remove(cd.shash)
			return none
		}
		native_state_set(cd, 3)
		g_native_mu.unlock()
		return none
	}
	// the cache's mark of any other refusal that depends only on the def and
	// its signature (native_rf_keeps), read and written as the host-bound
	// mark is, keyed also by this build and its switches (native_rf_path): a
	// warm process generates no def a process of the same build refused
	// (https://github.com/cx-home/cx-core-code/issues/473 S5). Not under
	// CX_NATIVE_STRICT (its fall-back note names the refusal at generation),
	// nor for a def of no identity (native_rf_id)
	rfid := native_rf_id(cd)
	rfm := native_refmark_on && rid == '' && !native_aot && !(native_train && held)
		&& !g_native_hostbound_off && !native_strict_on && rfid != 0
	rfheld := held && native_args_held(args)
	if rfm && os.exists(native_rf_path(rfid, sig, held, rfheld)) {
		if native_trace {
			why := os.read_file(native_rf_path(rfid, sig, held, rfheld)) or { '' }
			at := if held {
				' held'
			} else if disk {
				' disk'
			} else {
				''
			}
			native_tr('cx-native: refused ${cd.sname}/${cd.nparam}: kept (the cache\'s mark${at}): ${why}')
		}
		if held {
			cdm.native.gtried = true
			g_native_mu.unlock()
			return none
		}
		if disk {
			native_disk_seed_forget(mut cdm)
			g_native_mu.unlock()
			native_disk_seed_remove(cd.shash)
			return none
		}
		native_state_set(cd, 3)
		g_native_mu.unlock()
		return none
	}
	g_native_gen_hb = false
	cdm.native.gheld = held
	cdm.native.gdisk = disk
	if native_aot && native_trace {
		native_tr('cx-native: gen ${cd.sname}/${cd.nparam} held ${held} disk ${disk}')
	}
	// a lean signature (native_lean_top: a big collection argument signed
	// opaque) is tried first; a def that does not generate on it — its body
	// reads the collection natively — generates on the full one (ALT), as
	// it did before (https://github.com/cx-home/cx-core-code/issues/371)
	mut usig := sig.clone() // sig is the caller's (mut): its value, not a reference
	mut gen := NGenOut{}
	mut genok := false
	// a lean signature (native_sig_lean) is tried first; the full one, built
	// here only when the lean generation was refused (#473 S7b) and not kept
	// in native_try_x's frame, is its fallback. A full signature equal to the
	// lean one (the leaned argument's full shape is opaque too) is not tried
	// again: the lean try's refusal is the attempt's, as the one try was
	mut tried := false
	if leaned {
		g_native_gen_okf = 0
		g_native_gen_hb = false
		g_native_gen_hbe = false
		if o := native_gen_try(held, mut cdm, ds, cap, sig, prog, host, native_args_held(args)) {
			gen = o
			genok = true
			if native_trace {
				native_tr('cx-native: ${cd.sname}/${cd.nparam} signs its big collection arguments opaque')
			}
		} else {
			full := native_sig_full(args)
			if native_sig_hash(full) != native_sig_hash(sig) {
				cdm.native.swait = false
				usig = unsafe { full }
			} else {
				tried = true
			}
		}
	}
	if !genok {
		mut gtry := ?NGenOut(none)
		if !tried {
			g_native_gen_okf = 0
			g_native_gen_hb = false
			g_native_gen_hbe = false
			gtry = native_gen_try(held, mut cdm, ds, cap, usig, prog, host, native_args_held(args))
		}
		gen = gtry or {
			if g_native_gen_hb && hbm {
				// host-bound on this attempt (held and disk ones too, #425),
				// under the attempt's kind
				native_hb_mark(if g_native_gen_hbe { hbi ^ native_hb_even } else { hbi },
					sig, held)
			}
			// not on a disk attempt: its refusal is the cache's shape's (a hint that
			// may be wrong, change 15), not the def's under this signature — a mark
			// there stopped the def from learning its own shape again
			// (native_held_binding_test, the wrong cached shape)
			if rfm && !disk && native_rf_keeps(g_native_gen_why, cdm.native.swait, g_native_gen_hb) {
				native_rf_mark(rfid, sig, held, rfheld, g_native_gen_why)
				if native_trace {
					mut sk := []string{}
					for t in sig {
						sk << t.key()
					}
					native_tr('cx-native: mark ${cd.sname}/${cd.nparam} (${sk.join(', ')}) id ${rfid:016x} shash ${cd.shash:016x} held ${held} disk ${disk}: ${g_native_gen_why}')
				}
			}
			if held {
				// no shape tried generated: the def learns its shape from its
				// own runs as before, its state untouched (change 16)
				g_native_mu.unlock()
				return none
			}
			if disk {
				// the cache's shape did not generate (a self call's answer that
				// is not it, on these arguments): forgotten here and in the
				// cache, and the def learns its shape from its own runs as
				// before (change 15)
				native_disk_seed_forget(mut cdm)
				g_native_mu.unlock()
				native_disk_seed_remove(cd.shash)
				return none
			}
			swhy := if cdm.native.swait { 'self call ${cd.sname}: no noted answer' } else { '' }
			cdm.native.swait = false
			if !native_refusal_waits(mut cdm, swhy) {
				native_state_set(cd, 3)
				if rid != '' && native_refrec_on && rid !in g_native_recs {
					// refused for good under this identity: OUT declines the
					// def from the record, its unit not generated again
					native_rec_note(rid, native_rec_refused_line)
				}
			}
			g_native_mu.unlock()
			return none
		}
	}
	src := gen.src
	res := gen.res
	frees := gen.frees
	hnames := gen.hnames
	hosts := gen.hosts
	psites := gen.psites
	if rid != '' {
		if line := native_rec_line(fnv1a.sum64_string(src + native_cflags), res, frees,
			hnames, hosts, psites, ds, prog, cd)
		{
			// the tries' switches the generation answered under (G<n>;), for
			// a lazy site's fill (native_lazy_gen)
			native_rec_note(rid, if g_native_gen_okf != 0 { line + 'G${g_native_gen_okf};' } else { line })
			// each [par] site knows its unit's record, so its worker's key
			// joins it when built (native_par_worker_build: W<i>,<key>,<ptr>;)
			for i, ps in psites {
				mut pm := unsafe { ps }
				pm.rid = rid
				pm.ridx = i
				pm.rds = unsafe { ds }
			}
		}
	}
	// the host sites' gpass is set here, not in native_try_x: the call there (its
	// array argument) grew native_try_x's frame to 0xc10 against
	// native_try_frame_test's bar 0xc00 (cx-private#2181)
	native_hosts_gpass(hosts)
	sig = unsafe { usig }
	return NUnit{
		src:    src
		res:    res
		frees:  frees
		hnames: hnames
		hosts:  hosts
		psites: psites
	}
}

// native_enter calls a ready def's native function with the call context it
// reads: the evaluator's math and arena functions, the host-call context and
// the self-call depth counter (NativeCtx.depth, cx-private#2050: tcc has no
// thread-local on macOS, so the bound is a count in this frame). The context
// and the counter live here, not in native_try_x, whose frame sits under
// every ready call (cx-private#2068: the frame guard, native_try_frame_test).
@[noinline]
fn native_enter(f voidptr, ins &u64, out &u64, hctx &NHostCtx) int {
	mut depth := 0
	ctx := NativeCtx{
		sig:     unsafe { voidptr(&g_signal_pending) }
		pow_:    voidptr(native_pow)
		sqrt_:   voidptr(native_sqrt)
		alloc:   voidptr(native_arena_alloc)
		arena:   unsafe { voidptr(&hctx.ni.arena) }
		mark:    voidptr(native_arena_mark)
		release: voidptr(native_arena_release)
		fmtf:    voidptr(native_fmt_float)
		hcall:   voidptr(native_host_call)
		hctx:    voidptr(hctx)
		par:     voidptr(native_par_run)
		parw:    voidptr(native_par_worker)
		asy:     voidptr(native_async_spawn)
		asyw:    voidptr(native_async_join)
		depth:   unsafe { voidptr(&depth) }
	}
	fnp := NativeFn(f)
	return fnp(ins, out, &ctx)
}

// native_try_sign: native_try_x's sign path, at a call that reads the def's
// slot untried (state 0) — the unit's record or its generation, the frees'
// shapes, the link or the build. It answers 0: go on to the ready call; 1: the
// call runs on the compiled tree (native_try_x answers none); 2: native_try_x
// is called again (the slot turned ready or a [par] worker waited for its
// build). Its own function so none of its locals sit in native_try_x's frame
// (native_try_frame_test.v, https://github.com/cx-home/cx-private/issues/2181).
@[noinline]
fn native_try_sign(cd &CompiledDef, mut cdm CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, host &MatchEnv, cenv &MatchEnv, sign_now bool) int {
	mut disk := false
	// held: the caller holds this call's answer, or the call takes a held tree:
	// the def is signed at this call on a shape tried there (change 16)
	mut held := false
	if !sign_now && (cd.runs < native_hot_runs || cd.bails > 0) {
		// a def that ran natively in an earlier process (its learned answer
		// shape in the on-disk cache, change 15) turns native at its first
		// call, as OUT's image seeds make it
		if cd.bails > 0 || native_aot || native_train {
			return 1
		}
		mut found := false
		// read under the lock only (native_disk_seed answers its memo): a
		// [par] worker that read dtried before the first worker's read of
		// the cache set dseed ran the call on the compiled tree — three of
		// four workers at a def's first call (cx-examples#249)
		if cd.shash != 0 {
			g_native_mu.lock()
			found = native_disk_seed(mut cdm)
			g_native_mu.unlock()
		}
		if found && !cdm.native.dskip {
			disk = true
		} else if !cdm.native.gtried && (cenv.native_hold || native_args_held(args)) {
			// no shape in the cache (a first process): a call whose answer
			// the caller holds, or that takes a held tree, runs natively
			// now — learned on the compiled tree, binary-trees' stretch
			// tree (tree's first and largest call) was built as nested
			// arrays and copied into check's arena: 939–1,020 MB on the
			// program's first run against 256 MB on the runs after it
			held = true
		} else {
			return 1
		}
	}
	// an argument the ready call would decline on the item cap is not
	// signed for: native_ty keys every item (cx-private#2005: k-nucleotide's
	// 500,000 letters, signed by seven [par] workers at once, then
	// declined on every call)
	// (lever 7: within the def's native_arg_overs over-cap conversions
	// the call signs and converts under the raised cap)
	if native_args_over_cap(args)
		&& C.atomic_load_u64(voidptr(&cdm.native.overs)) >= native_arg_overs {
		return 1
	}
	mut sig := []&NTy{cap: args.len}
	// an argument the native kinds do not describe (null, a keyword, a
	// set, an empty or deep collection, an err a `::err` parameter
	// receives …) is carried opaque: the very node, handed to host calls
	// and answered back as it came; any native operation on it refuses
	// the def where it is (cx-private#1963, DIVERGE-1: every shape the
	// walker takes as an argument the native backend takes)
	// an err argument (one a `::err` parameter receives) is the errv
	// shape: native code passes it to no call (native_no_errv), so the
	// walker's rule — a call over an err answers the err — is never
	// crossed here
	// https://github.com/cx-home/cx-core-code/issues/371: a collection
	// argument of more than native_lean_items values is tried opaque
	// first (native_sig_lean), with no walk of its items (#473 S7b);
	// native_unit_of builds the full shape only when the lean generation
	// was refused, so no second signature lives in this frame (it sits
	// under every ready call: native_try_frame_test.v, cx-private#2068)
	leaned := native_sig_lean(args, mut sig, disk, mut cdm)
	if disk && native_kinds_differ(mut cdm, sig) {
		return 1
	}
	g_native_mu.lock()
	if native_state(cd) != 0 {
		g_native_mu.unlock()
		// in OUT the call that held the lock linked the unit from the
		// image, and the slot is ready: this call runs it (cx-private#1934
		// lever 8a — a [par] worker that reached the slot meanwhile ran
		// the whole call on the compiled tree: binary-trees' depth lines
		// 6, 8 and 10); a unit the image does not hold is being compiled
		// (state 1), and the call runs on the compiled tree as before
		if native_aot && !sign_now && native_state(cd) == 2 {
			return 2
		}
		// a [par] worker waits for it as one that read it building does
		// (cx-core-code#145): four workers meeting a def turned native
		// from the cache at its first call ran three calls on the
		// compiled tree, enough to pace the collector for several
		// threads (cx-examples#249)
		if !sign_now && par_worker_token() != 0 && native_wait_built(cd) == 2 {
			return 2
		}
		return 1
	}
	// the def's own answer: in OUT, the image's seed for its name and
	// arity types its self calls before any run of it (a def first
	// called from a compiled tree's run of a body refused natively —
	// binary-trees' check from main — had no noted answer here, and
	// gen_self_call refused it for good); the training run records the
	// noted answer it signs with as that seed, as rhint_of records a
	// callee's (cx-private#1934 lever 7)
	if skey := native_seed_key(cd) {
		if isnil(cdm.native.rhint) {
			if seed := native_seed_of(skey) {
				cdm.native.rhint = seed
				cdm.native.rtried = true
				if native_trace {
					native_tr('cx-native: seed ${skey} ${native_ty_seed(seed)}')
				}
			}
		}
		if !isnil(cdm.native.rhint) {
			g_native_seeds[skey] = native_ty_seed(cdm.native.rhint)
		}
	}
	// the unit's record or its generation (native_unit_of): none — the
	// lock is let go and the call runs on the compiled tree
	// native_unit_of writes the argument shapes the unit was generated
	// on (the lean ones, or the full ones when the def did not generate
	// on the lean ones) back to sig: no second signature in NUnit, which
	// lives in this frame (native_try_frame_test.v)
	u := native_unit_of(held, disk, leaned, cd, mut cdm, ds, cap, mut sig, prog, host, args) or {
		return 1
	}
	src := u.src
	res := u.res
	mut frees := unsafe { u.frees }
	hnames := u.hnames
	hosts := u.hosts
	psites := u.psites
	took := u.took
	rk := u.rk
	if !isnil(host) {
		for nm in hnames {
			if binding_shadows_def(host, nm, ds) {
				native_state_set(cd, 3)
				g_native_mu.unlock()
				return 1
			}
		}
	}
	mut sigall := sig.clone()
	for k, fr in frees {
		fv := native_free_read(fr, cap, host) or {
			native_state_set(cd, 3)
			g_native_mu.unlock()
			return 1
		}
		ft := native_ty(fv, 0) or {
			native_state_set(cd, 3)
			g_native_mu.unlock()
			return 1
		}
		sigall << ft
		// a scalar name of the defining scope: its native value, noted
		// at the scope's write count (NFree.kok)
		if !fr.cap && !fr.frame && !isnil(fr.ds) {
			if kv := native_scalar_bits(fv, ft) {
				frees[k].kok = true
				frees[k].kgen = fr.ds.gen
				frees[k].kv = kv
			}
		}
	}
	cdm.native.sig = sigall
	native_sig_note(mut cdm, sig)
	cdm.native.res = res
	cdm.native.frees = frees
	cdm.native.hnames = hnames
	cdm.native.hosts = hosts
	cdm.native.psites = psites
	// a training run generates and emits each [par] map site's worker with
	// its def, so the image links it whatever N the training run had: OUT
	// generates a worker only at the map's first run above the bound. The
	// sites are claimed here and built after the lock is let go: building
	// takes g_native_mu again (the generation, native_seeds_write)
	mut tps := []&NParSite{}
	if native_train {
		g_native_pw_mu.lock()
		for ps in psites {
			if ps.state == 0 {
				mut pm := unsafe { ps }
				pm.state = 1
				tps << ps
			}
		}
		g_native_pw_mu.unlock()
	}
	// OUT links a unit the image holds under the lock, so the slot
	// goes from untried to ready and no call reads it building: a call
	// queued on the lock meanwhile runs the unit (lever 8a, above)
	mut linked := false
	if native_aot {
		k := if took { rk } else { fnv1a.sum64_string(src + native_cflags) }
		if f := native_aot_find(k) {
			cdm.native.f = f
			if native_trace {
				cdm.native.key = k
				native_tr('cx-native: linked ${k:016x}')
			}
			native_state_set(cd, 2)
			linked = true
		}
	}
	if !linked && native_aot && (cd.impure || hosts.any(it.kind == 'eff' || it.kind == 'bfn')) {
		// OUT builds no unit with an effect or a by-name builtin site at
		// run time (cx-private#2047): one the training run did not sign — an
		// impure def it never returned from, a def whose compiled run it
		// never completed — stays on the compiled tree or the walker, as
		// before the seam, a named fall under the check (a pure unit learned
		// at a held call is still built here, change 16)
		if native_trace {
			native_tr('cx-native: not in the image ${cd.sname}/${cd.nparam} impure=${cd.impure} ${fnv1a.sum64_string(src + native_cflags):016x}')
		}
		if native_strict_on {
			native_fall_note(cd, 'its unit is not in the image')
		}
		native_state_set(cd, 3)
		g_native_mu.unlock()
		return 1
	}
	if !linked {
		native_state_set(cd, 1)
	}
	mut waited := false
	g_native_mu.unlock()
	for ps in tps {
		native_par_worker_build(ps, false)
	}
	if !linked {
		// a library already in the cache loads when the def turned native
		// from the cache (change 15), and its first call runs it when the
		// load is in within native_load_wait_ms — the load runs on a
		// thread of its own (cx-platform-flow#46 B1); a held call's
		// library is built on the calling thread, which runs it (change
		// 16); a unit libtcc builds in memory (5 ms, cx-private#2088) is
		// as ready as a cached library (native_build_first)
		waited = native_build_first(cd, src, held, disk)
	}
	// OUT links the function at the call that generates it and runs it
	// on that call: a def called once (n-body's main, its 500,000-step
	// loop) otherwise ran on the compiled tree, its native function never
	// called (cx-private#1934). The training run's sign (sign_now) has
	// its answer already and runs nothing.
	if !(native_aot || disk || held || waited) || sign_now || native_state(cd) != 2 {
		return 1
	}
	return 0
}

// cenv: the evaluating env of the call (a host call site's, native_host_call)
fn native_try_x(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, host &MatchEnv, cenv &MatchEnv, sign_now bool) ?cx.Node {
	$if cx_no_pack_process ? {
		// the embed profile runs no subprocess, the C compiler included
		return none
	}
	// the tier is off for this run (native_try_off_set: an interpreter case,
	// or an image whose library texts this run does not load, cx-core-code#358)
	if g_native_try_off {
		return none
	}
	mut cdm := unsafe { &CompiledDef(cd) }
	mut st := native_state(cd)
	if st == 1 {
		// a [par] worker waits for a function being built (cx-core-code#145)
		st = native_wait_built(cd)
	}
	if st == 3 || st == 1 {
		return none
	}
	// a hosted run's frame binding that shadows one of the function's call
	// names leaves the call to the compiled tree (native_try_hosted), checked
	// on the state this call read: a second load could read ready where this
	// one read untried, and skip the check
	if st == 2 && !isnil(host) {
		for nm in cdm.native.hnames {
			if binding_shadows_def(host, nm, ds) {
				return none
			}
		}
	}
	if st == 0 {
		// the sign path lives in native_try_sign (noinline), not here: its
		// locals — the signature, the unit, the frees' values, their options —
		// sat in this frame under every ready call (native_try_frame_test.v:
		// 0xc40 on box-2's clang against the bar 0xc00, cx-private#2181)
		match native_try_sign(cd, mut cdm, ds, cap, args, prog, host, cenv, sign_now) {
			1 {
				return none
			}
			2 {
				return native_try_x(cd, ds, cap, args, prog, host, cenv, sign_now)
			}
			else {}
		}
	}
	// ready
	nin := args.len + cdm.native.frees.len
	if nin != cdm.native.sig.len || nin > 32 {
		return none
	}
	// ni and hctx live in this frame (cx-examples#301): their addresses are
	// taken in `unsafe`, which V does not promote to the heap, and neither
	// outlives the call — native code and its host calls read them only while
	// f runs, and the answer is read back before the defer frees the arena.
	// The four lists start as the shared empty ones (an empty `[]T{}`
	// allocates a block, #657's contract; an append to a capacity-0 list
	// copies it out first). A key-of call made six allocations here; it
	// makes none now.
	// hold: the [?let] that binds this call's answer asked for it held (lever
	// 8b); read once here, so a def a host call reaches never sees it
	hold := cenv.native_hold
	if hold {
		mut ce := unsafe { &MatchEnv(cenv) }
		ce.native_hold = false
	}
	mut ni := NIn{
		arena: NArena{
			chunks: unsafe { native_no_u64s }
			spare:  unsafe { native_no_ptrs }
		}
		opqs:  unsafe { native_no_nodes }
		cg:    unsafe { native_no_caches }
	}
	defer {
		native_free_release(mut ni)
		ni.arena.free_all()
	}
	mut ins := [32]u64{}
	// one pointer, not three stamps, in this frame (native_try_frame_test.v)
	mut cpt := if native_cprof_on { native_cprof_start() } else { &NCprofT(unsafe { nil }) }
	ni.cap = native_arg_items_cap
	mut i := 0
	for i < args.len {
		ins[i] = ni.to_native(args[i], cdm.native.sig[i]) or {
			// an argument over the item cap: the def's first native_arg_overs
			// such calls convert it under the raised cap (lever 7) — the
			// arguments converted so far are dropped with the arena and
			// converted again, their given nodes with them
			if ni.cap == native_arg_items_cap
				&& C.atomic_fetch_add_u64(voidptr(&cdm.native.overs), 1) < native_arg_overs {
				ni.arena.free_all()
				ni.gv = unsafe { nil }
				ni.items = 0
				ni.opqs = unsafe { native_no_nodes }
				ni.cap = native_arg_items_max
				i = 0
				continue
			}
			if native_trace && C.atomic_load_u64(voidptr(&cdm.native.bails)) == 0
				&& native_count_bail(cd) == 1 {
				native_tr('cx-native: argument ${i} declined (shape, size or a persistent vector)')
			}
			return none
		}
		i++
	}
	ni.cap = 0
	for j, fr in cdm.native.frees {
		if fr.kok && fr.ds.gen == fr.kgen {
			// the scope holds the value noted at the sign (NFree.kok); a
			// capture of the name shadows it, as native_free_read answers
			if !isnil(cap) && cap.len > 0 && fr.name in *cap {
				return none
			}
			if native_trace && cdm.native.runs_traced < 3 {
				cdm.native.runs_traced++
				native_tr('cx-native: free ${j} ${fr.name} noted')
			}
			ins[args.len + j] = fr.kv
			continue
		}
		fv := native_free_read(fr, cap, host) or { return none }
		t := cdm.native.sig[args.len + j]
		// the thread's cache: the host frame's pool, else this thread's own
		// (cx-private#2007: spectral-norm's row lambda, called by a [par]
		// worker with no host, converted its captured 1,000-float u on each
		// of its 20,000 calls; a calling env's pool is no cache there, since
		// [par] gives each item a fresh one)
		// only a collection free is cached, so only it looks up the pool: a
		// scalar free (key-of's [?const] rows, once per call) took this
		// thread's pool lock for nothing (cx-examples#302)
		cacheable := (((t.k == .arr || t.k == .tup) && (fv.is_element() || fv.is_array_node()))
			|| (t.k == .rec && fv.is_map_node())) && !ty_has_opq(t)
		fpool := if !cacheable {
			unsafe { &FramePool(nil) }
		} else if !isnil(host) && !isnil(host.frame_pool) {
			host.frame_pool
		} else {
			native_thread_pool()
		}
		if native_trace && cdm.native.runs_traced < 3 {
			cdm.native.runs_traced++
			native_tr('cx-native: free ${j} ${fr.name} kind ${t.k} element ${fv.is_element()} pool ${!isnil(fpool)}')
		}
		if !isnil(fpool) {
			mut pool := unsafe { fpool }
			ins[args.len + j] = native_free_cached(mut ni, mut pool, u64(voidptr(cd)) + u64(j), fv, t) or {
				return none
			}
			continue
		}
		ins[args.len + j] = ni.to_native(fv, t) or { return none }
	}
	mut hctx := NHostCtx{
		impure: cd.impure
		ni:    unsafe { &ni }
		hosts:  cdm.native.hosts
		psites: cdm.native.psites
		env:    unsafe { cenv }
	}
	mut out := u64(0)
	if cd.impure {
		// cx-private#2047: an impure def's answers at its effect sites are
		// given back with the arena's marks (a loop's per round), and its arena
		// has no cap (Q2 (a): a bail could not leave for the walker)
		ni.arena.opqs = unsafe { voidptr(&ni.opqs) }
		ni.arena.nocap = true
		if native_pack_reuse_on {
			ni.pkon = true
			ni.arena.pkni = unsafe { voidptr(&ni) }
		}
	}
	if native_cprof_on {
		cpt.t1 = time.sys_mono_now()
	}
	// an atomic load: the optimizing build may be swapped in meanwhile (native_swap_in)
	rc := native_enter(voidptr(C.atomic_load_u64(voidptr(&cdm.native.f))), &ins[0],
		&out, &hctx)
	// whether an effect site acted, for run_compiled's check (cx-core-code#420 S2)
	C.cx_native_acted_set(if hctx.acted > 0 { 1 } else { 0 })
	if native_cprof_on {
		cpt.t2 = time.sys_mono_now()
	}
	if native_cprof_on && rc != 0 {
		native_cprof_add(cd.sname, cpt.t1 - cpt.t0, cpt.t2 - cpt.t1, 0, u64(ni.arena.gives), rc)
	}
	if rc != 0 && (hctx.acted > 0 || !isnil(cenv.native_raise)) {
		// an effect acted: the def is never run again from its start
		// (cx-private#2047, Q1 (a)) — the error an effect call raised is the
		// caller's to raise (MatchEnv.native_raise), an err an effect call
		// answered is the run's answer, a pending signal stops the program
		// (the walker meets it first), and any other bail is a refusal
		// naming the site
		if !isnil(cenv.native_raise) || g_signal_pending != 0 {
			return none
		}
		if hctx.has_eret {
			return hctx.eret
		}
		mut at := ''
		if hctx.eat >= 0 && hctx.eat < hctx.hosts.len {
			at = ' after the effect call `${hctx.hosts[hctx.eat].name}`'
		}
		if native_strict_on {
			native_fall_note(cd, 'its native run bailed after an effect${hctx.why}')
		}
		return mk_err('cx-err:CXER0001', 'internal: the native run of `${cd.sname}` stopped${at}${hctx.why} (cx-private#2047) — refused rather than run its effects again')
	}
	if rc != 0 {
		if cdm.native.dseed || cdm.native.gseed {
			// a run of a def turned native from the cache's shape bailed (a
			// host answer outside it): the shape is not the def's — forgotten
			// here and in the cache, one call's cost, and the def learns its
			// shape from its own runs as before (change 15); a shape a held
			// call tried is forgotten the same way (change 16)
			g_native_mu.lock()
			forgot := cdm.native.dseed || cdm.native.gseed
			if forgot {
				native_disk_seed_forget(mut cdm)
			}
			g_native_mu.unlock()
			if forgot {
				native_disk_seed_remove(cd.shash)
			}
			return none
		}
		b := native_count_bail(cd)
		if native_trace && b <= 3 {
			native_tr('cx-native: bail ${b} of ${voidptr(cd)}${hctx.why}')
		}
		if native_strict_on {
			native_fall_note(cd, 'its native run bailed${hctx.why}')
		}
		return none
	}
	native_count_answer(cd)
	if native_trace && cdm.native.tier == 3 && !cdm.native.ranopt {
		native_ran_opt(cd)
	}
	if native_trace && !cdm.native.ran {
		cdm.native.ran = true
		native_tr('cx-native: ran ${cdm.native.key:016x}')
	}
	if native_trace && ni.arena.peak > native_chunk {
		native_tr('cx-native: arena high-water ${ni.arena.peak} B (${cdm.native.key:016x})')
	}
	if hold && native_holdable(cd, ni) {
		return native_hold_answer(mut ni, out, cdm.native.res)
	}
	if cdm.native.res.k == .str {
		if big := ni.str_answer_back(out) {
			return big
		}
	}
	// one answer path: a second one (the measured call's) held its own
	// answer slot in this frame (native_try_frame_test.v, 0xc20)
	ans := ni.from_native(out, cdm.native.res)
	if native_cprof_on {
		native_cprof_done(&ni, cd.sname, cpt)
	}
	return ans
}

// native_sig_lean: https://github.com/cx-home/cx-core-code/issues/371 — sig
// becomes the lean signature (each collection argument native_lean_top
// answers for opaque, its items not typed: #473 S7b), or the full one; true
// when an argument was leaned. A kept shape signs the def at its first call
// only on the argument kinds the earlier process signed on
// (cx-core-code#363): the lean kinds, or the full ones the def generated on
// then — read by building the full signature, as before. Not inlined: its
// locals stay out of native_try_x's frame (native_try_frame_test.v).
@[noinline]
fn native_sig_lean(args []cx.Node, mut sig []&NTy, disk bool, mut cdm CompiledDef) bool {
	mut leaned := false
	for i, a in args {
		if native_lean_on && native_lean_top(a, i, mut cdm) {
			sig << nty(.opq)
			leaned = true
		} else {
			sig << native_ty(a, 0) or { nty(.opq) }
		}
	}
	dsig := cdm.native.dsig
	if leaned && disk && dsig != 0 && native_sig_hash(sig) != dsig {
		full := native_sig_full(args)
		if native_sig_hash(full) == dsig {
			sig = unsafe { full }
			return false
		}
	}
	return leaned
}

// native_sig_full: the full signature of a call's arguments (the fallback of
// a lean try)
fn native_sig_full(args []cx.Node) []&NTy {
	mut sig := []&NTy{cap: args.len}
	for a in args {
		sig << native_ty(a, 0) or { nty(.opq) }
	}
	return sig
}

// native_cprof_done: a measured call's stamps once its answer is read back
// (CX_NATIVE_CALL_PROF=1), out of native_try_x's frame (native_try_frame_test.v)
@[noinline]
fn native_cprof_done(ni &NIn, name string, cpt &NCprofT) {
	native_cprof_add(name, cpt.t1 - cpt.t0, cpt.t2 - cpt.t1, time.sys_mono_now() - cpt.t2,
		u64(ni.arena.gives), 0)
}

// NCprofT: a measured call's stamps (CX_NATIVE_CALL_PROF=1): on the heap, made
// only while the switch is on, so native_try_x's frame holds one pointer
struct NCprofT {
mut:
	t0 u64
	t1 u64
	t2 u64
}

@[noinline]
fn native_cprof_start() &NCprofT {
	return &NCprofT{
		t0: time.sys_mono_now()
	}
}

// native_str_back_piece: the bytes str_answer_back copies before it gives the
// pages it has copied back; an answer under two pieces is read back whole
const native_str_back_piece = i64(4 << 20)

// native_str_back_piece_floor: the read-back's piece (the default since
// https://github.com/cx-home/cx-private/issues/2121 P5; P4 built it behind
// CX_NATIVE_RSS_FLOOR=1, M2): the read-back's peak is the answer and one piece,
// so k-nucleotide's 125 MB dna held 4 MB over its own size with the 4 MB piece;
// 256 KB is 500 page-range gives instead of 31
const native_str_back_piece_floor = i64(256 << 10)

__global g_native_str_back_pc = i64(-1)

// native_str_back_pc: the read-back's piece — CX_NATIVE_STR_BACK_PIECE=<bytes>
// (64 KB or more), else native_str_back_piece (4 MB, as before P5) under the
// off arm CX_NATIVE_RSS_FLOOR=0, else native_str_back_piece_floor (the
// default); read once
fn native_str_back_pc() i64 {
	if g_native_str_back_pc < 0 {
		v := os.getenv('CX_NATIVE_STR_BACK_PIECE').i64()
		g_native_str_back_pc = if v >= 65536 {
			v
		} else if os.getenv('CX_NATIVE_RSS_FLOOR') == '0' {
			native_str_back_piece
		} else {
			native_str_back_piece_floor
		}
	}
	return g_native_str_back_pc
}

// big_chunk_of: the big chunk of the arena (one mapped for an allocation over
// the standard size) that holds all of [p, p+n), as its start and its mapped
// end; none when the bytes are anywhere else (a given node's, a standard
// chunk's, the V heap's)
fn (a &NArena) big_chunk_of(p u64, n i64) ?(u64, u64) {
	mut cs := []u64{cap: a.nchunks()}
	if a.first != 0 {
		cs << a.first
	}
	cs << a.chunks
	for c in cs {
		if c & 1 == 0 {
			continue
		}
		base := c & ~u64(1)
		end := base + u64(unsafe { *(&i64(voidptr(base))) })
		if p >= base + u64(native_big_header) && p + u64(n) <= end {
			return base, end
		}
	}
	return none
}

// str_answer_back reads a def's string ANSWER back when its bytes fill a big
// chunk of the call's arena (https://github.com/cx-home/cx-private/issues/2121,
// S2b: k-nucleotide's dna answers its 125 MB sequence out of one fused line
// join, and the plain read-back below — a clone, then the arena's unmap — held
// both copies at once: the full port's peak 245 MB against the read alone's
// 125). It copies a piece at a time and gives each page it has copied back to
// the system as it goes (cxn_chunk_decommit), so the peak is the answer and one
// piece. Only the whole answer of a call, after its run: nothing reads the
// arena's bytes after this but the arena's own release.
fn (ni &NIn) str_answer_back(v u64) ?cx.Node {
	if v == 0 {
		return none
	}
	hdr := unsafe { &u64(voidptr(v)) }
	n := i64(unsafe { hdr[0] })
	// the threshold stays the default piece's: a smaller piece (P4) changes
	// how the big answers are read back, not which ones
	if n < 2 * native_str_back_piece || native_str_back_off() {
		return none
	}
	piece := native_str_back_pc()
	if _ := ni.given_of(v) {
		return none
	}
	p := unsafe { hdr[1] }
	pg := u64(C.cxn_page_bytes())
	if pg == 0 || pg & (pg - 1) != 0 {
		return none
	}
	ni.arena.big_chunk_of(p, n) or { return none }
	// uninitialised: malloc_noscan zero-fills under vgc, and a large block's
	// memset touches every page of it before the first byte is copied — the
	// two copies at once again (the clone's own cost: 244 MB either way)
	mut buf := &u8(unsafe { nil })
	$if vgc ? {
		buf = &u8(C.builtin__vgc_malloc_noscan_opts(usize(n + 1), false))
	} $else {
		buf = unsafe { malloc_noscan(isize(n + 1)) }
	}
	if isnil(buf) {
		return none
	}
	// the first page wholly inside the answer: the bytes before it share a
	// page with the chunk's header and the answer's own
	mut gone := (p + pg - 1) & ~(pg - 1)
	mut off := i64(0)
	for off < n {
		m := if n - off < piece { n - off } else { piece }
		unsafe { vmemcpy(buf + off, &u8(voidptr(p)) + off, int(m)) }
		off += m
		lim := (p + u64(off)) & ~(pg - 1)
		if lim > gone {
			C.cxn_chunk_decommit(voidptr(gone), usize(lim - gone))
			gone = lim
		}
	}
	unsafe {
		buf[n] = 0
	}
	if native_trace {
		native_tr('cx-native: string answer read back in pieces, ${n} B, its pages given back as copied')
	}
	return cx.mk_string(unsafe { tos(buf, int(n)) })
}

// native_str_back_off: CX_NATIVE_STR_BACK=0 reads every string answer back
// whole (the clone), the off arm of str_answer_back
fn native_str_back_off() bool {
	return os.getenv('CX_NATIVE_STR_BACK') == '0'
}

// native_nest_defers: the nested unit NCD of call N (lever 6 of
// cx-private#1934) waits for the def N names while that def may still sign
// on its own — untried and not refused (state 0, no bail), or being built
// (state 1) — for the nested unit's first native_hot_runs runs past its own
// hot count; the call is evaluated meanwhile, so the def signs at it (a
// [par] worker waits for its build there) and its unit, the whole def, runs
// the subtree. https://github.com/cx-home/cx-core-code/issues/317: tally's
// recursive call in fannkuch-redux is a nested unit (tally its sibling) and
// every call of tally but the top-level ones goes through it, so the two
// reach their hot count on the same call; the nested site asked first, the
// [par] worker waited for its build, and it then answered every call of
// tally — tally/2 never signed and left no shape or library in the cache.
// With several workers the unlocked run counts made it a race, decided one
// way in a cold run and the other in its warm run, which then built tally's
// unit ('cx-native: collected after a build', cli_umbrella_test's [par]
// warm run). A def that is ready, refused or never called here leaves the
// nested unit as before; OUT and the training run keep their own order.
fn native_nest_defers(ncd &CompiledDef, n &CN, ds &Scope) bool {
	if native_aot || native_train || ncd.runs < native_hot_runs
		|| ncd.runs >= 2 * native_hot_runs || native_state(ncd) != 0 {
		return false
	}
	cl := call_d_resolve(n, ds)
	if isnil(cl) {
		return false
	}
	callee := cl.compiled()
	if isnil(callee) || voidptr(callee) == voidptr(ncd) {
		return false
	}
	st := native_state(callee)
	return st == 1 || (st == 0 && C.atomic_load_u64(voidptr(&callee.bails)) == 0)
}

// native_settle_heap: the collector's memory in use at or under which a
// background build collects once when its function is published
// (native_build_bg) — a program whose heap is past it does not stop for the
// megabyte a build leaves
const native_settle_heap = usize(16) << 20

// native_build_bg is native_build on a thread of its own, the cold run's
// build (cx-core-code#145): when the function is published it collects once.
// What the runs before the sign, generating the unit and running the C
// compiler left is small objects under the collector's goal, so no cycle ran
// between a cold run's start and its end and each of its builds stood on the
// one before (fannkuch-redux 11 under [par]: five units built in the run's
// first 1.3 s, +192 one-page spans and 2.6 MB of free spans at the end
// against 0.6 warm; 14.1 MB resident cold against 11.2 warm). The explicit
// cycle frees it and returns the free spans to the system: 12.6 MB cold.
// A library found in the on-disk cache is no build: nothing was compiled, so
// nothing collects (a warm [par] worker reaches native_build_bg on a cache hit
// when it calls a def before its learned shape; an image's linked functions
// never come here, native_aot builds on the calling thread).
fn native_build_bg(cd0 &CompiledDef, src string) {
	native_build_bg_h(cd0, src, native_drain_hold())
}

// native_build_bg_h is native_build_bg under HOLD, taken by its caller before
// the spawn (native_build_first)
fn native_build_bg_h(cd0 &CompiledDef, src string, hold NDrainHold) {
	// a unit in the built table is no build either: native_load_xh answers
	// it from there (cx-core-code#400; native_bg_cache_test's second build
	// of one key under libtcc, which leaves no library on disk)
	cached := native_lib_cached(src) || native_built_has(src)
	native_build_h(cd0, src, hold)
	if cached || gc_memory_use() > native_settle_heap {
		return
	}
	if native_trace {
		native_tr('cx-native: collected after a build')
	}
	C.atomic_fetch_add_u64(voidptr(&g_native_bg_collects), 1)
	gc_collect()
}

// native_build_first builds a def's unit at its first native call
// (native_try_x) and answers whether the call may run the function: a
// [par] worker waited for a build started on a thread of its own, or a
// load came in inside native_load_wait_ms.
//
// No evaluating thread joins a library load (cx-platform-flow#46 B1): a
// library on disk, or a unit libtcc builds in memory, used to load on the
// calling thread, and on a busy box one dlopen took 0.5-2.0 s and loads
// queue on dyld's lock — a sched callback's thread waited there with core's
// serve gate closed, and every request waited (the flow host's run-8
// sample: 1,201 of 2,569 samples in dlopen_from). The load now runs on a
// thread of its own (native_build_post, one a unit) and the caller waits for
// it at most native_load_wait_ms, and only when no other load is in flight
// (g_native_loads): on a quiet box a cached library is in by then and the
// call runs it, as before; past the bound the slot reads building (state 1)
// and the call runs on the tier it has, the compiled tree, until the load
// publishes the function (the path a cold unit's background build takes).
// libtcc's in-memory build is a load too: its relocation resolves the
// unit's libc symbols through dlsym, which takes dyld's lock. A held call
// whose unit needs the optimizing compiler builds on the calling thread
// still (change 16: its answer is held in the unit's arena), a [par] worker
// waits for the load past the bound, and OUT and CX_NATIVE=sync build as
// before.
@[noinline]
fn native_build_first(cd &CompiledDef, src string, held bool, disk bool) bool {
	if native_sync || native_aot {
		native_build(cd, src)
		return false
	}
	// a unit this process built or loaded already publishes from the built
	// table on this thread: no thread, no compile (cx-core-code#400)
	if native_built_has(src) {
		native_build(cd, src)
		if par_worker_token() != 0 {
			return native_wait_built(cd) == 2
		}
		return native_state(cd) == 2
	}
	loads := native_lib_cached(src) || (native_tcc_mem_on() && native_tcc_dir() != '')
	if held && !loads {
		native_build(cd, src)
		return false
	}
	if held || (disk && loads) {
		// the caller waits only while no other load is in flight: one that is
		// means dyld's lock is taken or about to be, and the loads queue —
		// a turn making forty first calls waited forty bounds (2 s), one
		// per unit, behind them (design-flow46a's case 4)
		busy := C.atomic_fetch_add_u64(voidptr(&g_native_loads), 1) > 0
		ch := chan bool{cap: 1}
		native_loader_put(src, NWait{
			cd:   cd
			ch:   ch
			post: true
			hold: native_drain_hold()
		})
		if busy {
			if native_trace {
				native_tr('cx-native: a load is in flight: the compiled tree runs until this one is in')
			}
		} else {
			select {
				_ := <-ch {}
				native_load_wait_ms * time.millisecond {
					if native_trace {
						native_tr('cx-native: load past ${native_load_wait_ms} ms: the compiled tree runs until it is in')
					}
				}
			}
		}
		// a [par] worker waits for the load as the workers that read the
		// slot building do (cx-core-code#145): it holds no serve gate, and
		// workers on the compiled tree pace the collector for several threads
		if par_worker_token() != 0 {
			return native_wait_built(cd) == 2
		}
		return native_state(cd) == 2
	}
	// the exit's hold is taken here, before the thread starts: a program
	// that ended before its build thread ran left nothing at all — no
	// source, no shape (box-p under a parallel native set, cx-core-code#363)
	native_loader_put(src, NWait{
		cd:   cd
		hold: native_drain_hold()
	})
	// the [par] worker that starts the build waits for it as the
	// others do (cx-core-code#145)
	return par_worker_token() != 0 && native_wait_built(cd) == 2
}


// ── one build a key, one loader thread (cx-core-code#400) ───────────────────
// native_build_first started a thread a unit load (native_build_post, or
// native_build_bg_h for a cold unit), and every one of them waited on one
// serial thing — the in-memory tcc compile's mutex, dyld's lock, the
// compiler — so a process that loads programs faster than that drains (a
// corpus run grading twelve cases of one 300-def module) piled up a live
// thread a load, 3,587 of them, each holding its load's def and source; and
// the same 300 units were compiled once a case, 3,600 builds. Now a unit
// this process built or loaded is in the built table by key, and a load of
// it publishes from there at once on the calling thread (native_load_xh
// answers from the table: no compile, no file, no dlopen); every other load
// is one record on the loader queue, served in order by one loader thread,
// where a later record of a key the thread has built meanwhile is a table
// read too.

struct NBuilt {
	f    voidptr
	tier int
}

__global (
	g_native_built_mu = sync.new_mutex()
	g_native_built    = map[u64]NBuilt{}
)

fn native_built_get(k u64) ?NBuilt {
	g_native_built_mu.lock()
	defer {
		g_native_built_mu.unlock()
	}
	if b := g_native_built[k] {
		return b
	}
	return none
}

fn native_built_put(k u64, f voidptr, tier int) {
	if isnil(f) {
		return
	}
	g_native_built_mu.lock()
	g_native_built[k] = NBuilt{
		f:    f
		tier: tier
	}
	g_native_built_mu.unlock()
}

// native_built_has: SRC's unit is in the built table
fn native_built_has(src string) bool {
	k := fnv1a.sum64_string(src + native_cflags)
	g_native_built_mu.lock()
	defer {
		g_native_built_mu.unlock()
	}
	return k in g_native_built
}

// NWait is one load waiting on the loader queue: native_build_post's (CH
// set, the caller may wait on it) or native_build_bg_h's (CH nil), under the
// hold its caller took before it was queued. It holds no source: the key's
// record does, once (DESIGN-400 addendum 1 step 1).
struct NWait {
	cd   &CompiledDef = unsafe { nil }
	ch   chan bool
	post bool
	hold NDrainHold
}

// NKeyLoad is one key on the loader queue: its unit's source, once, and the
// loads waiting on it. A load of a key already queued or being built queues
// nothing new: it waits on the key's record (cx-core-code#400: twelve cases
// of a 300-def module queued 3,300 records, each with its def and its ~23 KB
// source, while the first case's 300 units compiled — 108-118 MB peak).
@[heap]
struct NKeyLoad {
	k   u64
	src string
mut:
	waiters []NWait
	// hold: the drain hold of a dropped load, kept for the key's build when
	// every load that waited on it belonged to a program that ended
	// (native_programs_dropped)
	hold NDrainHold
	held bool
}

__global (
	g_native_lq_mu   = sync.new_mutex()
	g_native_lq      []u64
	g_native_lq_head int
	g_native_lq_keys map[u64]&NKeyLoad
	g_native_lq_sem  = sync.new_semaphore()
	g_native_lq_on   bool
	// g_native_lq_peak: the most source records the queue held at once
	// (native_loader_threads_test: one a key, not one a load)
	g_native_lq_peak int
)

// native_loader_put queues W on SRC's key — a new record only for a key not
// queued or building — and starts the loader thread at the first load
fn native_loader_put(src string, w NWait) {
	k := fnv1a.sum64_string(src + native_cflags)
	g_native_lq_mu.lock()
	if k in g_native_lq_keys {
		mut r := g_native_lq_keys[k] or { unsafe { nil } }
		r.waiters << w
		g_native_lq_mu.unlock()
		return
	}
	g_native_lq_keys[k] = &NKeyLoad{
		k:       k
		src:     src
		waiters: [w]
	}
	if g_native_lq_keys.len > g_native_lq_peak {
		g_native_lq_peak = g_native_lq_keys.len
	}
	g_native_lq << k
	if !g_native_lq_on {
		g_native_lq_on = true
		spawn native_loader()
	}
	g_native_lq_mu.unlock()
	g_native_lq_sem.post()
}

// native_loader_queued_peak answers the most source records the loader queue
// held at once (native_loader_threads_test, cx-core-code#400)
pub fn native_loader_queued_peak() int {
	g_native_lq_mu.lock()
	n := g_native_lq_peak
	g_native_lq_mu.unlock()
	return n
}

// native_loader serves the loader queue in order, for the process: a key's
// first waiter builds its unit, the rest publish from the built table; a load
// that waits on the key while it builds is served in the same turn. The
// record and its source go when no load waits on the key any more.
fn native_loader() {
	for {
		g_native_lq_sem.wait()
		g_native_lq_mu.lock()
		k := g_native_lq[g_native_lq_head]
		g_native_lq_head++
		if g_native_lq_head == g_native_lq.len {
			g_native_lq.clear()
			g_native_lq_head = 0
		}
		mut r := g_native_lq_keys[k] or {
			g_native_lq_mu.unlock()
			continue
		}
		g_native_lq_mu.unlock()
		for {
			g_native_lq_mu.lock()
			ws := r.waiters
			r.waiters = []NWait{}
			if ws.len == 0 && r.held {
				// no load waits any more (their programs ended): the key is
				// built still, into the built table, for the next load of it
				mut h := r.hold
				r.held = false
				g_native_lq_mu.unlock()
				native_load_xh(r.src, mut h) or {
					if native_trace {
						native_tr('cx-native: build failed: ${err}')
					}
				}
				continue
			}
			if ws.len == 0 {
				g_native_lq_keys.delete(k)
				g_native_lq_mu.unlock()
				break
			}
			g_native_lq_mu.unlock()
			for w in ws {
				if w.post {
					native_build_post(w.cd, r.src, w.ch, w.hold)
				} else {
					native_build_bg_h(w.cd, r.src, w.hold)
				}
			}
		}
	}
}
// native_load_wait_ms: how long a def's first call waits for its unit's load
// (native_build_first) before it runs on the compiled tree
const native_load_wait_ms = 50

// native_build_post is native_build on a loader thread: it posts on CH when
// the function is published or refused (CH holds one, so a post no caller
// waits for any more does not block)
fn native_build_post(cd &CompiledDef, src string, ch chan bool, hold NDrainHold) {
	native_build_h(cd, src, hold)
	C.atomic_fetch_sub_u64(voidptr(&g_native_loads), 1)
	ch <- true
}

__global (
	// g_native_loads: the first-call loads in flight on loader threads
	// (native_build_first): a caller waits for its own only when it is the one
	g_native_loads u64
)

// native_build compiles (or finds in the cache) and loads the library, then
// publishes the function. Any failure refuses the slot.
fn native_build(cd0 &CompiledDef, src string) {
	native_build_h(cd0, src, native_drain_hold())
}

// native_build_h is native_build under HOLD, taken by its caller — before
// the spawn, for a build on a thread of its own (native_build_first)
fn native_build_h(cd0 &CompiledDef, src string, hold0 NDrainHold) {
	mut cd := unsafe { &CompiledDef(cd0) }
	// the exit waits for this build until its compiler is started, not for
	// the compile (cx-core-code#363; design-flow46a: a flow host exits ~40
	// times a run, and an exit that waited on native work stalled 58 s): a
	// program that ended between the signing and the compiler's start left
	// a lone <key>.<pid>.c and no shape, and every later process built the
	// unit again. From the compiler's start its own shell lands the library
	// (native_cc_build), whether this process lives or not.
	mut hold := hold0
	defer {
		hold.release()
	}
	if native_emit_dir != '' {
		// units.txt beside the sources: `key<TAB>name/arity` per unit, so a
		// reader finds a def's generated C by name (cx-private#2051's test)
		uk := fnv1a.sum64_string(src + native_cflags)
		os.mkdir_all(native_emit_dir) or {}
		if mut uf := os.open_append(os.join_path(native_emit_dir, 'units.txt')) {
			uf.writeln('${uk:016x}\t${cd.sname}/${cd.nparam}') or {}
			uf.close()
		}
	}
	// the shape is in the cache before the function is published: [par]
	// workers waiting for this build run the program's last calls as soon as
	// it is, and the program ends; a write after the publish died with the
	// process when it was slower than they were (cx-core-code#284: 7 of 20
	// alone on box-p beside a store row's disk load — the next process ran
	// band's first calls on the compiled tree). It is written before the
	// build, too (cx-core-code#363): a process that ends while the compiler
	// runs keeps no shape otherwise, though the library lands — and the next
	// process signed the def on other arguments, another unit. A build that
	// fails takes the shape it wrote away again. The state stays 1
	// meanwhile: native_note reads it and notes nothing, a bail or a forget
	// needs a published function.
	seed := native_build_seed(cd)
	mut wrote := false
	if seed != '' {
		if native_seed_pause > 0 {
			time.sleep(native_seed_pause * time.millisecond)
		}
		wrote = native_disk_seed_write(cd.shash, seed)
	}
	f, tier := native_load_xh(src, mut hold) or {
		if native_trace {
			native_tr('cx-native: build failed: ${err}')
		}
		// the program ended while the unit built: its library lands (or is
		// in the cache) and nothing loads it here; the shape stays with it
		if wrote && !(native_exiting() && native_lib_cached(src)) {
			native_disk_seed_remove(cd.shash)
		}
		native_state_set(cd, 3)
		return
	}
	g_native_mu.lock()
	cd.native.f = f
	cd.native.tier = tier
	if native_trace {
		cd.native.key = fnv1a.sum64_string(src + native_cflags)
	}
	native_state_set(cd, 2)
	g_native_mu.unlock()
	if tier == 1 {
		// tcc built it: the optimizing build replaces it when ready
		native_swap_later(cd, unsafe { nil }, src)
	}
}

// native_build_seed: the shape native_build keeps in the cache for the def
// it built ('' none). A def whose compiled runs noted no answer shape
// (rtried, no rhint: an answer no native shape describes, mandelbrot's row
// bytes) keeps the no-shape mark: a later process turns it native at its
// first call, its source the same as this one's (cx-examples#249)
fn native_build_seed(cd &CompiledDef) string {
	g_native_mu.lock()
	defer {
		g_native_mu.unlock()
	}
	shape := if cd.shash == 0 || cd.native.dseed || native_aot || native_train {
		''
	} else if !isnil(cd.native.rhint) {
		native_ty_seed(cd.native.rhint)
	} else if cd.native.rtried {
		native_noshape_seed
	} else {
		''
	}
	if shape == '' || cd.native.asig == 0 {
		return shape
	}
	return '${shape}\n${native_seed_sig_tag}${cd.native.asig:016x}'
}

// native_seed_sig_tag starts a kept shape's last line: the argument kinds
// the def signed on (cx-core-code#363). A def turned native from the cache
// at its first call signs on that call's kinds; when they are not the ones
// the earlier process signed on, its source and key are not the library's
// in the cache, and the process built and loaded a new one (flow_host:
// f--seq-append/2's second argument an integer at the 64th call, a sequence
// at the first). Such a call leaves the def to its hot call, as in the
// earlier process.
const native_seed_sig_tag = 'sig='

// native_kinds_differ: a def turned native from a kept shape at its first
// call (native_try_x, disk) whose argument kinds are not those the shape was
// signed on — other kinds make another unit than the cache's library, so the
// def waits for its hot call, as in the process that kept the shape (marked
// dskip: the kept shape is not read for it again). Out of native_try_x, as
// every block its ready calls do not run: its locals grew the frame every
// native call runs under (native_try_frame_test, cx-private#2068).
@[noinline]
fn native_kinds_differ(mut cdm CompiledDef, sig []&NTy) bool {
	if cdm.native.dsig == 0 || native_sig_hash(sig) == cdm.native.dsig {
		return false
	}
	cdm.native.dskip = true
	if native_trace {
		native_tr('cx-native: first call kinds are not the kept shape\'s ${cdm.sname}/${cdm.nparam}: the def waits for its hot call')
	}
	return true
}

// native_sig_note keeps the argument kinds the def signs on (under
// g_native_mu), for the shape native_build keeps (native_build_seed)
@[noinline]
fn native_sig_note(mut cdm CompiledDef, sig []&NTy) {
	cdm.native.asig = native_sig_hash(sig)
}

// native_sig_hash: the argument kinds of a signing call, as one number
fn native_sig_hash(sig []&NTy) u64 {
	mut parts := []string{cap: sig.len}
	for t in sig {
		parts << native_ty_seed(t)
	}
	h := fnv1a.sum64_string(parts.join('\x1f'))
	return if h == 0 { u64(1) } else { h }
}

// ── change 15 (cx-examples#249): learned answer shapes kept in the cache ──
// A def's answer shape, learned in the run that signs it (its note, rhint),
// is written beside its library in the on-disk cache, keyed by the def's text
// (CompiledDef.shash: name, parameters, body); a later process reads it at
// the def's first call and turns the def native there, its library loaded on
// the calling thread when the cache holds it — as OUT's image seeds do for a
// built program. The shape is a hint as a note is: generation refuses a self
// call whose answer is not it, and a host answer outside it bails the call
// (rhint_of). binary-trees' stretch tree, the first call of tree and the
// largest, was the learning run, built as nested arrays (~600 MB) and copied
// into check's arena; it is now held in tree's arena and checked in place.
// performance_budget.md §6.

// native_seed_salt: the build a shape was learned by — the core commit cx was
// built from and the C flags — folded into its key, so a cx whose generator
// changed reads no shape another build learned (the library cache keys by the
// generated source and the flags already)
const native_seed_salt = fnv1a.sum64_string($d('cx_core_commit', 'unknown') + '|' + native_cflags)

fn native_disk_seed_path(h u64) string {
	k := (h ^ native_seed_salt) * u64(1099511628211)
	return os.join_path(os.cache_dir(), 'cx-native', '${k:016x}.seed')
}

// native_disk_seed_forget drops a cache shape the def turned native on (under
// g_native_mu): the def is untried again, learns its shape from its own runs
// (native_note) and signs on it, and the cache is not read for it again in
// this process
fn native_disk_seed_forget(mut cdm CompiledDef) {
	cdm.native.rhint = unsafe { nil }
	cdm.native.rtried = false
	cdm.native.dseed = false
	cdm.native.dtried = true
	cdm.native.gseed = false
	cdm.native.gtried = true
	C.atomic_store_u64(voidptr(&cdm.native.bails), 0)
	native_state_set(cdm, 0)
	if native_trace {
		native_tr('cx-native: cached shape forgotten ${cdm.sname}/${cdm.nparam}')
	}
}

// native_disk_seed_remove removes a shape that is not the def's from the
// cache, so a later process does not pay its failed generation or its bail
// at the def's first call; the def's own learned shape is written there again
// when it signs (native_build)
fn native_disk_seed_remove(h u64) {
	os.rm(native_disk_seed_path(h)) or {}
}

// native_disk_seed reads the def's learned shape from the cache once (under
// g_native_mu); true when the cache holds one
fn native_disk_seed(mut cdm CompiledDef) bool {
	if cdm.native.dtried {
		return cdm.native.dseed
	}
	cdm.native.dtried = true
	mut text := os.read_file(native_disk_seed_path(cdm.shash)) or { return false }
	text = text.trim_space()
	nl := text.last_index('\n') or { -1 }
	if nl >= 0 && text[nl + 1..].starts_with(native_seed_sig_tag) {
		cdm.native.dsig = text[nl + 1 + native_seed_sig_tag.len..].parse_uint(16, 64) or { 0 }
		text = text[..nl].trim_space()
	}
	if text.trim_space() == native_noshape_seed {
		// the def turned native with no answer shape: generated as then, its
		// answer unnoted (a bail forgets the mark as it forgets a shape)
		cdm.native.rtried = true
	} else {
		t := native_ty_of_seed(text.trim_space()) or { return false }
		if isnil(cdm.native.rhint) {
			cdm.native.rhint = t
			cdm.native.rtried = true
		}
	}
	cdm.native.dseed = true
	if native_trace {
		native_tr('cx-native: learned shape from the cache ${cdm.sname}/${cdm.nparam} ${text.trim_space()}')
	}
	return true
}

// native_noshape_seed: the cache's mark for a def that turned native with no
// learned answer shape (native_build); no shape's seed text is it
const native_noshape_seed = '-'

// native_seed_pause: CX_NATIVE_SEED_PAUSE_MS, a test's pause of the builder
// just before native_build keeps a learned shape in the cache — the slow write
// a loaded box makes (cx-core-code#284, native_noshape_seed_test)
const native_seed_pause = os.getenv('CX_NATIVE_SEED_PAUSE_MS').int()

// native_disk_seed_write keeps a learned shape in the cache (written aside,
// then renamed: a reader sees the whole text or none)
fn native_disk_seed_write(h u64, seed string) bool {
	path := native_disk_seed_path(h)
	if os.exists(path) {
		return false
	}
	os.mkdir_all(os.dir(path)) or { return false }
	native_sweep_later()
	tmp := '${path}.${os.getpid()}'
	os.write_file(tmp, seed) or { return false }
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return false
	}
	return true
}

// ── where a unit's files sit (cx-core-code#359) ─────────────────────────────
// A library loads in time that follows the entry count of the directory its
// file sits in: dlopen's mapSegments -> fcntl, the kernel registering the
// code signature of a file it has not seen, took 777-854 ms for a fresh
// library in a directory of 400,000 entries on a quiet box-p (2.7-4.1 s on
// box-2) against 100-117 ms in a small one or a SUBdirectory of the big one,
// and nothing evicted from the cache then (native_sweep_later does), so a long-lived machine's cx-native/
// grew to ~390,000 entries (box-2) and a server's first requests waited
// seconds behind one such load (dyld's loader lock). So a unit's libraries
// (<key>.dylib, <key>.tcc.dylib and the temporary names they are built
// under) sit in cx-native/<the key's first two hex digits>/ — 256 shards —
// and the optimizing build's jobs in cx-native/jobs/, the one directory its
// shell globs on every pass (it globbed cx-native/ itself: 1.5 s a pass on
// box-2); its output is written beside the library it becomes. Nothing lists cx-native/ any more. Entries
// an older cx left there stay where they are: no lookup names them (a unit
// whose library sits only there is built again into its shard, once), and
// they can be removed by hand. The shapes (<key>.seed), the kept sources
// (CX_NATIVE_KEEP) and the locks stay where they were: those are opened by
// name, never loaded.
fn native_unit_dir(root string, key string) string {
	return os.join_path(root, key[..2])
}

fn native_jobs_dir(root string) string {
	return os.join_path(root, 'jobs')
}

// ── the cache's bound (cx-core-code#448) ─────────────────────────────────────
// Nothing removed an entry, so the cache grew with every distinct program
// (box-2: 428,424 files), and a process killed inside a build left its
// <key>.<pid>.* files for good: the exit drain runs at an exit only. So a
// process about to write to the cache starts, at most once in
// native_sweep_every_s over all processes (sweep.stamp's time), one detached
// niced shell that
//   1. removes the pid-named files older than an hour — no build runs that
//      long, and a younger one may be a live build's, or that of a compiler
//      whose process is gone (native_cc_build);
//   2. trims each directory to its share of CX_NATIVE_CACHE_MAX files (default
//      native_cache_max), the least recently used first (ls -tu): 3/10 the
//      shapes at the root, 3/10 the 256 unit shards, 1/5 the host-bound marks
//      (hb/, one file a refused def; a mark is never read, only looked for, so
//      the oldest go first), 1/10 the packs. A new subdirectory needs a share.
// What is left of the bound is the locks (a fixed set, never removed: an
// flock is on the file, not its name) and the jobs. A removed entry is built
// or learned again when it is wanted; a library a process has loaded stays
// mapped. Between two sweeps the cache can pass the bound by what an hour
// writes. A cache with no stamp is new, or an older cx's: it gets its stamp,
// and its first sweep an hour later. CX_NATIVE_KEEP's process sweeps nothing.
const native_cache_max = 40000
const native_sweep_every_s = 3600

__global (
	g_native_swept u64
)

fn native_sweep_later() {
	if C.atomic_fetch_add_u64(voidptr(&g_native_swept), 1) != 0 {
		return
	}
	root := os.join_path(os.cache_dir(), 'cx-native')
	stamp := os.join_path(root, 'sweep.stamp')
	last := os.file_last_mod_unix(stamp)
	if last > 0 && time.now().unix() - last < native_sweep_every_s {
		return
	}
	if os.getenv('CX_NATIVE_KEEP') != '' {
		return
	}
	os.mkdir_all(root) or { return }
	os.write_file(stamp, '') or { return }
	if last == 0 {
		return
	}
	mut max := os.getenv('CX_NATIVE_CACHE_MAX').int()
	if max <= 0 {
		max = native_cache_max
	}
	keep := fn (n int) int {
		return if n < 1 { 1 } else { n }
	}
	trim := 'trim() { cd "\$1" 2>/dev/null || return; nice -n 10 ls -1tup | grep -v -e / -e sweep.stamp | tail -n +\$((\$2 + 1)) | nice -n 10 xargs rm -f; cd "\$r"; }'
	native_sh_detached('r=${os.quoted_path(root)}; cd "\$r" || exit; ${trim}; '
		+ 'nice -n 10 find . -path ./locks -prune -o -type f -name "*.[0-9]*" -mmin +60 -exec rm -f {} +; '
		+ 'trim . ${keep(max * 3 / 10)}; trim hb ${keep(max / 5)}; trim packs ${keep(max / 10)}; '
		+ 'for d in [0-9a-f][0-9a-f]; do trim "\$d" ${keep(max * 3 / 10 / 256)}; done')
}

// native_lib_cached: the cache holds the library for this source
fn native_lib_cached(src string) bool {
	k := fnv1a.sum64_string(src + native_cflags)
	key := '${k:016x}'
	ext := dl.get_shared_library_extension()
	dir := native_unit_dir(os.join_path(os.cache_dir(), 'cx-native'), key)
	return os.exists(os.join_path(dir, '${key}${ext}'))
		|| (native_tcc_dir() != '' && os.exists(os.join_path(dir, '${key}.tcc${ext}')))
		|| (native_pack_on() && os.exists(os.join_path(dir, '${key}.pk')))
}

// ── the pack: one image a load batch (cx-core-code#394) ──────────────────────
// Each unit's optimized build is a library of its own (<key>.dylib), and every
// library dyld maps pays at least one 16 KB page for each of its segments
// whatever the unit's size: a connector a-std walk that loaded 42 units held
// 42 more images than the walker (__TEXT +1.3 MB, __LINKEDIT +0.65,
// __DATA_CONST +0.67 dirty by dyld's fixups: +2.6 MB resident). The pack
// links a batch's units into ONE library, each unit's cxn_main renamed
// cxn_<key> as `cx build --native` links them (build_native_link).
//
// The batch: the units one process loaded. A unit no pack holds writes its
// pack source once, <key>.pack.c beside its library (its C source under the
// rename; kept, as the library is); a unit a pack holds loads from that pack:
// its <key>.pk names it, the process opens it (dyld maps it once; every later
// open answers the same image) and reads cxn_<key>. A process that loaded its
// units from two or more images — packs, or units' own libraries — queues at
// its exit one job for the optimizing compiler's shell (native_pack_exit):
// compile every unit it loaded whose library and pack source the cache holds
// (cc built the unit, so cc builds the pack) into packs/<pk>.dylib, <pk> the
// hash of the batch's keys, then write each packed unit's <key>.pk. So the
// first runs may load from several images (a cold run's units are tcc builds
// whose cc libraries land after it), and the run after a re-pack loads the
// batch from one. The pack is built after the process is gone, niced, as the
// unit builds are; the exit waits only for the job file's write. A pack that
// no longer opens drops the unit's <key>.pk and the unit loads its own
// library. Units are keyed by their source's hash, so a pack never holds a
// stale build of a key. CX_NATIVE_PACK=0 turns the pack off.
__global (
	g_native_pack_on   = -1
	g_native_pack_mu   = sync.new_mutex()
	g_native_pack_keys []string
	g_native_pack_imgs []string
	g_native_pack_dir  string
	g_native_pack_h    map[string]voidptr
)

fn native_pack_on() bool {
	if g_native_pack_on < 0 {
		g_native_pack_on = if os.getenv('CX_NATIVE_PACK') == '0' { 0 } else { 1 }
	}
	return g_native_pack_on == 1
}

// native_pack_load counts unit KEY of this process's batch, loaded from image
// IMG (a pack's path, or the unit's own library)
fn native_pack_load(dir string, key string, img string) {
	if key in g_native_pack_keys {
		return
	}
	if C.atomic_fetch_add_u64(voidptr(&g_native_drain_set), 1) == 0 {
		C.atexit(native_drain_exit)
	}
	g_native_pack_dir = dir
	g_native_pack_keys << key
	if img !in g_native_pack_imgs {
		g_native_pack_imgs << img
	}
}

// native_pack_find answers unit KEY's function from the pack its <key>.pk
// names, or none (no pack holds it, or the pack does not open)
fn native_pack_find(dir string, udir string, key string, ext string) ?voidptr {
	pk := os.join_path(udir, '${key}.pk')
	pack := os.read_file(pk) or { return none }
	g_native_pack_mu.lock()
	defer {
		g_native_pack_mu.unlock()
	}
	mut h := g_native_pack_h[pack] or { unsafe { nil } }
	if h == unsafe { nil } {
		h = dl.open_opt(pack, dl.rtld_now) or { unsafe { nil } }
		if h != unsafe { nil } {
			g_native_pack_h[pack] = h
		}
	}
	if h == unsafe { nil } {
		os.rm(pk) or {}
		return none
	}
	f := dl.sym_opt(h, 'cxn_${key}') or {
		os.rm(pk) or {}
		return none
	}
	native_pack_load(dir, key, pack)
	if native_trace {
		// a load line naming the unit's library under the cache, as every
		// trace reader counts them, with the pack that holds it
		native_tr('cx-native: pack ${pack} ${os.join_path(udir, key)}${ext}')
	}
	return f
}

// native_pack_note counts unit KEY, which no pack holds, and writes its pack
// source when the cache has none
fn native_pack_note(dir string, udir string, key string, src string) {
	g_native_pack_mu.lock()
	defer {
		g_native_pack_mu.unlock()
	}
	pc := os.join_path(udir, '${key}.pack.c')
	if !os.exists(pc) {
		os.mkdir_all(udir) or { return }
		tmp := '${pc}.${os.getpid()}'
		os.write_file(tmp, '#define cxn_main cxn_${key}\n' + src) or {
			os.rm(tmp) or {}
			return
		}
		os.rename(tmp, pc) or {
			os.rm(tmp) or {}
			return
		}
	}
	native_pack_load(dir, key, key)
}

// native_pack_exit queues the pack of this process's batch for the optimizing
// compiler's shell when the batch loaded from two or more images
fn native_pack_exit() {
	g_native_pack_mu.lock()
	defer {
		g_native_pack_mu.unlock()
	}
	if g_native_pack_keys.len < 2 || g_native_pack_imgs.len < 2 {
		return
	}
	dir := g_native_pack_dir
	pdir := os.join_path(dir, 'packs')
	pid := os.getpid()
	ext := dl.get_shared_library_extension()
	// the batch's units cc built, each with its pack source: a cold run's
	// units whose cc library lands after it wait for the next run's pack,
	// and the pack is named by the units it holds
	mut keys := []string{}
	for k in g_native_pack_keys {
		udir := native_unit_dir(dir, k)
		if os.exists(os.join_path(udir, '${k}${ext}')) && os.exists(os.join_path(udir, '${k}.pack.c')) {
			keys << k
		}
	}
	keys.sort()
	g_native_pack_keys.clear()
	g_native_pack_imgs.clear()
	if keys.len < 2 {
		return
	}
	pk := '${fnv1a.sum64_string(keys.join(' ') + native_cflags):016x}'
	pack := os.join_path(pdir, '${pk}${ext}')
	tmp := os.join_path(pdir, '${pk}.${pid}.tmp${ext}')
	cc := os.getenv_opt('CC') or { 'cc' }
	mut j := strings.new_builder(8192)
	// the pack when it is not there yet, from the units' pack sources; then
	// each packed unit's <key>.pk, written aside and renamed into place
	j.write_string('{ mkdir -p ${os.quoted_path(pdir)}; [ -e ${os.quoted_path(pack)} ] || { nice -n 10 ${os.quoted_path(cc)} ${native_cflags} -o ${os.quoted_path(tmp)}')
	for k in keys {
		j.write_string(' ' + os.quoted_path(os.join_path(native_unit_dir(dir, k), '${k}.pack.c')))
	}
	j.write_string(' && mv -f ${os.quoted_path(tmp)} ${os.quoted_path(pack)}; }; rm -f ${os.quoted_path(tmp)}; ')
	for k in keys {
		ix := os.join_path(native_unit_dir(dir, k), '${k}.pk')
		j.write_string('[ -e ${os.quoted_path(pack)} ] && printf %s ${os.quoted_path(pack)} > ${os.quoted_path(ix)}.${pid} && mv -f ${os.quoted_path(ix)}.${pid} ${os.quoted_path(ix)}; ')
	}
	j.write_string('}')
	jdir := native_jobs_dir(dir)
	os.mkdir_all(jdir) or { return }
	jtmp := os.join_path(jdir, 'pack-${pk}.${pid}.jtmp')
	os.write_file(jtmp, j.str() + '\n') or {
		os.rm(jtmp) or {}
		return
	}
	os.rename(jtmp, os.join_path(jdir, 'pack-${pk}.${pid}.cc.job')) or {
		os.rm(jtmp) or {}
		return
	}
	g_native_ccq_mu.lock()
	if !g_native_ccq_on {
		g_native_ccq_on = true
		native_cc_shell(jdir)
	}
	g_native_ccq_mu.unlock()
	if native_trace {
		native_tr('cx-native: pack later ${pk} (${keys.len} units)')
	}
}

const native_cflags = '-O2 -shared -fPIC -ffp-contract=off -fno-fast-math -w'

// ── the tcc build (cx-private#2050, #1934 slice 4) ──────────────────────────
// The run-time tier compiles a hot def's unit with the tcc V ships
// (thirdparty/tcc beside the pinned v: tcc 0.9.28, the one `v -cc tcc`
// names — on macOS a `-gc e` build of cx itself resolves it to cc, since the
// vgc runtime needs a thread-local tcc lacks (fork #350); the generated unit
// has none, so tcc compiles it) in tens of milliseconds where cc -O2 takes
// hundreds, so a `cx run` script's hot functions are native within the run
// that signed them. The unit is written once (the key is the source's hash,
// as before): the tcc build is <key>.tcc.dylib in the cache, the optimizing
// compiler's <key>.dylib beside it, and a cache holding the optimized library
// loads that one. The flags in the key stay cc's: an image's linked table
// (native_aot_find) is keyed by the same hash, and one source serves both
// compilers (the unit head branches on __TINYC__).
//
// native_tcc_dir: the directory holding tcc.exe and lib/libtcc1.a, resolved
// once, at the first unit a process loads (never at start-up: a run that
// turns nothing native pays no lookup) — CX_NATIVE_TCC names it (0 turns
// the tcc build off: cc builds the library as before), else the link kit beside cx carries V's copy
// (native-kit/tcc, make cli-kit), else the V tree cx was built from
// (cx_tcc_dir, baked in by the Makefile); '' when none is found, and the
// tier builds with cc as before.
__global (
	g_native_tcc_mu    = sync.new_mutex()
	g_native_tcc_dir   string
	g_native_tcc_known bool
)

fn native_tcc_dir() string {
	g_native_tcc_mu.lock()
	if !g_native_tcc_known {
		g_native_tcc_dir = native_tcc_find()
		g_native_tcc_known = true
	}
	d := g_native_tcc_dir
	g_native_tcc_mu.unlock()
	return d
}

fn native_tcc_find() string {
	e := os.getenv('CX_NATIVE_TCC')
	if e == '0' {
		return ''
	}
	mut cands := []string{}
	if e != '' {
		cands << e
	} else {
		here := os.dir(os.executable())
		cands << os.join_path(here, 'native-kit', 'tcc')
		cands << os.join_path(here, 'tcc')
		baked := $d('cx_tcc_dir', '')
		if baked != '' {
			cands << baked
		}
	}
	for d in cands {
		if os.exists(os.join_path(d, 'tcc.exe')) && os.exists(os.join_path(d, 'lib', 'libtcc1.a')) {
			return d
		}
	}
	return ''
}

// native_tcc_build compiles CFILE into the shared library OUT with V's tcc;
// the error names tcc's output. The library paths are passed explicitly:
// V's tcc.exe is built with its install path relative to the working
// directory of V's tree, so it finds libtcc1.a nowhere else by itself.
//
// tcc.exe signs the library it writes on macOS (`codesign -f -s - OUT`
// through system()), and syspolicyd / amfid serialize signature assessment:
// 60 processes of a parallel test selection building at once stalled process
// exec on the whole box for minutes (cx-private#2088). So the build runs in
// one of native_sign_slots box-wide slots (native_sign_slot) — at most two
// codesign children at a time across every cx process.
fn native_tcc_build(cfile string, out string) ! {
	mut slot := native_sign_slot()
	defer {
		slot.release()
	}
	if !slot.held && native_exiting() {
		return error('cx-native: the program ended')
	}
	d := native_tcc_dir()
	tcc := os.join_path(d, 'tcc.exe')
	r := os.execute('${os.quoted_path(tcc)} -L${os.quoted_path(os.join_path(d, 'lib'))} -I${os.quoted_path(os.join_path(d,
		'include'))} -I${os.quoted_path(os.join_path(d, 'lib', 'include'))} -shared -w -o ${os.quoted_path(out)} ${os.quoted_path(cfile)}')
	if r.exit_code != 0 {
		return error('tcc: ${r.output}')
	}
}

// ── the box-wide build locks (cx-private#2088) ──────────────────────────────
// Advisory flock(2) locks (the sign slots under /tmp/cx-native-sign-<uid>,
// one set for the box; the unit stripes under <cache>/cx-native/locks): the kernel
// drops a lock when its holder exits, killed or not, so a lock is never left
// behind. sign.<i>.lock (i < native_sign_slots) are the tcc build's slots;
// u<k % 64>.lock serializes the build of one unit key across processes, so a
// unit the cache gains while a process waits is loaded, not built and signed
// again (one unit = one library). A lock file that cannot be opened (a cache
// directory not writable) leaves the build unlocked, as before.
#include <sys/file.h>

fn C.flock(fd int, operation int) int

fn C.atomic_fetch_sub_u64(voidptr, u64) u64

const native_sign_slots = 2
const native_unit_stripes = u64(64)

struct NativeLock {
mut:
	f    os.File
	held bool
}

fn (mut l NativeLock) release() {
	if l.held {
		C.flock(l.f.fd, 8) // LOCK_UN
		l.f.close()
		l.held = false
	}
}

fn native_locks_dir() string {
	d := os.join_path(os.cache_dir(), 'cx-native', 'locks')
	os.mkdir_all(d) or {}
	return d
}

// native_sign_dir holds the sign slots: one directory for every cx process of
// the user on the box, whatever its HOME or XDG_CACHE_HOME — a parallel test
// selection gives each test a HOME of its own, and slots under HOME's cache
// were 2 per HOME (8 HOMEs signed 16 at once: native_tcc_sign_box_test)
fn native_sign_dir() string {
	d := '/tmp/cx-native-sign-${os.getuid()}'
	os.mkdir_all(d) or {}
	return d
}

// native_lock_take takes the exclusive lock on PATH, waiting for a holder
// unless NB; answers busy = true when NB and another process holds it
fn native_lock_take(path string, nb bool) (NativeLock, bool) {
	mut f := os.open_file(path, 'a', 0o644) or { return NativeLock{}, false }
	op := if nb { 2 | 4 } else { 2 } // LOCK_EX, LOCK_NB
	for {
		if C.flock(f.fd, op) == 0 {
			return NativeLock{
				f:    f
				held: true
			}, false
		}
		if C.errno == C.EINTR {
			continue
		}
		break
	}
	f.close()
	return NativeLock{}, nb
}

// native_sign_slot waits for one of the box's native_sign_slots slots
fn native_sign_slot() NativeLock {
	locks := native_sign_dir()
	for {
		for i in 0 .. native_sign_slots {
			l, busy := native_lock_take(os.join_path(locks, 'sign.${i}.lock'), true)
			if !busy {
				return l
			}
		}
		// a waiter of a program that ended gives its build up (cx-private#2089)
		if native_exiting() {
			return NativeLock{}
		}
		time.sleep(10 * time.millisecond)
	}
	return NativeLock{}
}

// SignSlot is one of the box's sign slots held by a caller outside this
// file: `cx build` signs every program it writes (codesign
// --remove-signature, then --force --sign -), a codesign child of a cx
// process like tcc's, under the same 2 slots
pub struct SignSlot {
mut:
	l NativeLock
}

// sign_slot_take waits for one of the box's sign slots
pub fn sign_slot_take() SignSlot {
	return SignSlot{
		l: native_sign_slot()
	}
}

pub fn (mut s SignSlot) release() {
	s.l.release()
}

// ── the exit drain (cx-private#2089) ─────────────────────────────────────────
// A program can end while its tier's tcc builds run in background threads:
// exit() left each build's <key>.<pid>.c and signed <key>.<pid>.tcc.dylib in
// the cache and its tcc.exe child running on as an orphan. native_drain_exit,
// registered with atexit at the first tcc build, sets the program-ended flag
// and waits (at most native_drain_ms) for the builds in flight: one holding a
// sign slot finishes and renames its library into the cache, one waiting for
// a slot gives up and removes its files.
const native_drain_ms = 10000

fn native_exiting() bool {
	return C.atomic_load_u64(voidptr(&g_native_exiting)) != 0
}

// native_drain_enter counts a tcc build in flight, registering the drain at
// the first; true (counted)
fn native_drain_enter() bool {
	if C.atomic_fetch_add_u64(voidptr(&g_native_drain_set), 1) == 0 {
		C.atexit(native_drain_exit)
	}
	C.atomic_fetch_add_u64(voidptr(&g_native_inflight), 1)
	return true
}

fn native_drain_exit() {
	C.atomic_store_u64(voidptr(&g_native_exiting), 1)
	t0 := time.ticks()
	for C.atomic_load_u64(voidptr(&g_native_holds)) > 0 && time.ticks() - t0 < native_hold_ms {
		time.sleep(2 * time.millisecond)
	}
	for C.atomic_load_u64(voidptr(&g_native_inflight)) > 0 && time.ticks() - t0 < native_drain_ms {
		time.sleep(5 * time.millisecond)
	}
	native_src_pending_sweep()
	native_pack_exit()
}

// ── sources no compiler owns yet (cx-core-code#382) ───────────────────────────
// A unit's source <key>.<pid>.c is written before its build reaches a
// compiler: the build thread removes it when the build ends in this process,
// and the optimizing compiler's forked shell removes it when the compile ends
// (native_cc_build). An exit that overtook a build between the two — past the
// hold's bound, or a build still waiting for its unit lock or sign slot — left
// the source in the cache for good (pcore371-w1: 38 after four cold runs of
// the #371 walk, 2-18 a run). Each source is pending from its write until a
// shell owns it or its build removed it; the exit drain removes what is still
// pending after its waits (a build that had not started its compiler by then
// starts none that lands: the process is ending). Under CX_NATIVE_KEEP the
// sources stay, as a kept build's do.
__global (
	g_native_src_mu      = sync.new_mutex()
	g_native_src_pending map[string]bool
)

fn native_src_pending_add(cfile string) {
	native_sweep_later()
	if C.atomic_fetch_add_u64(voidptr(&g_native_drain_set), 1) == 0 {
		C.atexit(native_drain_exit)
	}
	g_native_src_mu.lock()
	g_native_src_pending[cfile] = true
	g_native_src_mu.unlock()
}

fn native_src_pending_drop(cfile string) {
	g_native_src_mu.lock()
	g_native_src_pending.delete(cfile)
	g_native_src_mu.unlock()
}

fn native_src_pending_sweep() {
	if os.getenv('CX_NATIVE_KEEP') != '' {
		return
	}
	g_native_src_mu.lock()
	for f, _ in g_native_src_pending {
		os.rm(f) or {}
	}
	g_native_src_pending.clear()
	g_native_src_mu.unlock()
}

// ── the hold (cx-core-code#363) ─────────────────────────────────────────────
// A build is held from its start (native_build) until its compiler is
// started or it ends: the exit waits for the holds at most native_hold_ms —
// file writes and a fork, not a compile. The optimizing compiler's shell
// renames its library into place itself (native_cc_build), so the build
// lands after this process is gone; the exit never waits for cc.
const native_hold_ms = 500

__global (
	g_native_holds u64
)

struct NDrainHold {
mut:
	on bool
}

fn native_drain_hold() NDrainHold {
	if C.atomic_fetch_add_u64(voidptr(&g_native_drain_set), 1) == 0 {
		C.atexit(native_drain_exit)
	}
	C.atomic_fetch_add_u64(voidptr(&g_native_holds), 1)
	return NDrainHold{
		on: true
	}
}

fn (mut h NDrainHold) release() {
	if h.on {
		h.on = false
		C.atomic_fetch_sub_u64(voidptr(&g_native_holds), 1)
	}
}

// native_unit_lock waits for the lock of unit key K's stripe
fn native_unit_lock(k u64) NativeLock {
	l, _ := native_lock_take(os.join_path(native_locks_dir(), 'u${k % native_unit_stripes}.lock'),
		false)
	return l
}

// native_cc_start_pause: CX_NATIVE_CC_START_PAUSE_MS, a test's pause of an
// optimizing build just before its shell starts — the program ends inside
// it (native_warm_cache_test, cx-core-code#363)
const native_cc_start_pause = os.getenv('CX_NATIVE_CC_START_PAUSE_MS').int()

// native_cc_build compiles CFILE into the shared library LIB with the
// optimizing compiler ($CC, else cc) under native_cflags: written as TMP and
// renamed to LIB by the same shell once the compiler succeeded, so a build
// whose process is gone before the compiler ends (killed, or past the exit
// drain's bound) still lands under the name a process loads — the rename on
// the build thread died with the process and left <key>.<pid>.dylib
// (cx-core-code#363). The shell removes the source and a failed build's
// output as well (the source stays under CX_NATIVE_KEEP), and answers the
// compiler's status. The build's hold (HOLD) is let go once that shell is
// forked, not before: an exit between the two left the shape and
// <key>.<pid>.c and no library (design-core363a 01:58 (b)).
fn native_cc_build(cfile string, tmp string, lib string, mut hold NDrainHold) ! {
	if native_cc_start_pause > 0 {
		time.sleep(native_cc_start_pause * time.millisecond)
	}
	cc := os.getenv_opt('CC') or { 'cc' }
	src_rm := if os.getenv('CX_NATIVE_KEEP') == '' { ' ${os.quoted_path(cfile)}' } else { '' }
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c', '{ { ${os.quoted_path(cc)} ${native_cflags} -o ${os.quoted_path(tmp)} ${os.quoted_path(cfile)} && mv -f ${os.quoted_path(tmp)} ${os.quoted_path(lib)}; }; r=\$?; rm -f ${os.quoted_path(tmp)}${src_rm}; exit \$r; } 2>&1'])
	p.set_redirect_stdio()
	p.run()
	// the shell is forked: it lands the library whether this process lives,
	// and removes the source itself (cx-core-code#382)
	native_src_pending_drop(cfile)
	hold.release()
	out := p.stdout_slurp()
	p.wait()
	rc := p.code
	p.close()
	if rc != 0 {
		return error('cc: ${out}')
	}
}

// ── the optimizing build after the tcc build (cx-private#2050, piece 5) ────
// A unit tcc built is built again with the optimizing compiler (cc -O2) in
// the background, and the RUNNING process puts that build in tcc's place:
// the bar's "a background re-compile with the optimizing compiler replaces
// the tcc code in a long-running process". Before, the build started at the
// process's exit and only later processes loaded it, so a long run kept
// tcc's code (n-body cold 1,265 ms against 938 on box-1).
//
// The build: each unit this process loaded as a tcc build is written as a
// job file <key>.<pid>.cc.job in the cache, and ONE detached shell, started
// at the first job, sources the jobs one after another (niced, so it yields
// the program its cores) and ends once this process is gone and no job is
// left. Each build writes <key>.<pid>.cc.dylib and renames it into place only
// when the compiler succeeded, so a build killed half way leaves no library
// under the name a process loads; a unit already in the cache is skipped. The
// process's exit does not wait for the shell, and the shell is reaped by the
// system (the sh that system() starts exits at once; the subshell it leaves
// is the init process's child).
//
// The swap: a watcher thread of this process (native_swap_watch) polls for
// each unit's <key>.dylib, loads it and stores its function where the
// published def (or [par] worker site) keeps it. Calls read the function
// with an atomic load (native_try_x), so a call runs either build whole;
// a call already in tcc's code finishes there. No library is ever closed,
// so the tcc code a call is still in, and any answer pointing into a
// library's constant data, stay valid. The two builds are the same source:
// the only file-scope data a unit writes is none (string literals and
// cxn_empty_tree are read only), so the swap carries no state across.
__global (
	g_native_ccq_mu = sync.new_mutex()
	g_native_ccq_on bool
	g_native_sw_mu  = sync.new_mutex()
	g_native_sw     []NSwap
	g_native_sw_on  bool
)

// NSwap: a tcc-built function waiting for its optimizing build (lib), with
// the job that makes it; cd or ps names where the function is published
struct NSwap {
	key string
	k   u64 // the unit's key: the built table's entry moves to the optimized function
	lib string
	job string
	cd  &CompiledDef = unsafe { nil }
	ps  &NParSite    = unsafe { nil }
}

// native_cc_later queues the optimizing build of unit KEY (source SRC, its
// library LIB) for this process's cc shell. The source is written in DIR (the
// cache), the job in DIR's jobs directory — the one the shell globs, so a
// source a killed process left never lengthens its glob — and the build's
// output beside LIB until the rename (cx-core-code#359). It queues the job whole or
// nothing: a program that ends while a build thread is between the source's
// write and the job's rename left a lone <key>.<pid>.cc.c in the cache
// (cx-private#2088's own steps: a unit libtcc built in memory on a build
// thread queues this at once). It counts as a build in flight for the exit
// drain, and a program that has ended queues nothing.
fn native_cc_later(dir string, key string, src string, lib string, ext string) {
	native_drain_enter()
	defer {
		C.atomic_fetch_sub_u64(voidptr(&g_native_inflight), 1)
	}
	if native_exiting() {
		return
	}
	native_sweep_later()
	tag := '${key}.${os.getpid()}.cc'
	jdir := native_jobs_dir(dir)
	os.mkdir_all(jdir) or { return }
	cfile := os.join_path(dir, '${tag}.c')
	os.write_file(cfile, src) or { return }
	if g_native_cc_later_pause_ms > 0 {
		time.sleep(g_native_cc_later_pause_ms * time.millisecond)
	}
	tmp := os.join_path(os.dir(lib), '${tag}${ext}')
	cc := os.getenv_opt('CC') or { 'cc' }
	rm := if os.getenv('CX_NATIVE_KEEP') == '' {
		'rm -f ${os.quoted_path(tmp)} ${os.quoted_path(cfile)}'
	} else {
		'rm -f ${os.quoted_path(tmp)}'
	}
	job := '{ [ -e ${os.quoted_path(lib)} ] || { nice -n 10 ${os.quoted_path(cc)} ${native_cflags} -o ${os.quoted_path(tmp)} ${os.quoted_path(cfile)} && mv -f ${os.quoted_path(tmp)} ${os.quoted_path(lib)}; }; ${rm}; }'
	// the job file appears whole: written aside, renamed into the shell's glob
	jtmp := os.join_path(jdir, '${tag}.jtmp')
	os.write_file(jtmp, job + '\n') or {
		os.rm(jtmp) or {}
		os.rm(cfile) or {}
		return
	}
	os.rename(jtmp, os.join_path(jdir, '${tag}.job')) or {
		os.rm(jtmp) or {}
		os.rm(cfile) or {}
		return
	}
	g_native_ccq_mu.lock()
	if !g_native_ccq_on {
		g_native_ccq_on = true
		native_cc_shell(jdir)
	}
	g_native_ccq_mu.unlock()
	if native_trace {
		native_tr('cx-native: cc later ${key}')
	}
}

// native_cc_shell starts the one detached shell that builds this process's
// jobs: it sources every <key>.<pid>.cc.job (removing each after), and when
// none is left it ends if this process is gone, else looks again in 100 ms.
// It reads whether the process lives BEFORE it looks for jobs: a job renamed
// into place just before the process ended is found by that look (the
// liveness read after the look let it end with the job and its source left)
//
// The shell holds no descriptor of this process but 0-2, which it points at
// /dev/null (cx-core-code#359): started with system(), it inherited every
// descriptor open at that moment — a pipe another thread had just made for a
// child's output (os.Process: pipe(), then fork, then the parent closes the
// child's end) stayed open in the shell, and the shell outlives that child
// and ends only once this process is gone, so a read of that pipe here never
// saw its end: the flow host's AUTOMATION driver sat at 0% CPU in read()
// with the pipe's only other holder its own cc shell (box-p, 12-06). So the
// shell is forked here and its child closes every descriptor from 3 up
// before it execs /bin/sh — close, execv and _exit, nothing else between
// the fork and the exec (the process has other threads). The sh it runs
// backgrounds the loop and exits at once, as system()'s did; it is reaped
// here.
fn C.execv(path &char, argv &&char) i32
fn C.getdtablesize() i32

fn native_cc_shell(dir string) {
	p := os.getpid()
	d := os.quoted_path(dir)
	sh := 'p=${p}; while :; do a=1; kill -0 \$p 2>/dev/null || a=0; n=0; for j in ${d}/*.${p}.cc.job; do [ -e "\$j" ] || continue; n=1; . "\$j"; rm -f "\$j"; done; [ \$n = 1 ] && continue; [ \$a = 1 ] || break; sleep 0.1; done'
	native_sh_detached(sh)
}

// native_sh_detached runs the sh program SH in a detached shell of its own
// that holds no descriptor of this process (native_cc_shell says why)
fn native_sh_detached(sh string) {
	cmd := '( ${sh} ) </dev/null >/dev/null 2>&1 &'
	argv := [&char(c'sh'), &char(c'-c'), &char(cmd.str), &char(unsafe { nil })]
	mut top := C.getdtablesize()
	if top <= 0 || top > 65536 {
		top = 65536
	}
	pid := C.fork()
	if pid == 0 {
		for fd := i32(3); fd < top; fd++ {
			C.close(fd)
		}
		C.execv(c'/bin/sh', unsafe { &&char(&argv[0]) })
		C._exit(127)
	}
	if pid > 0 {
		mut status := 0
		C.waitpid(pid, &status, 0)
	}
}

// native_swap_later: a function published from a tcc build (a def's, cd, or
// a [par] site's worker, ps) is replaced by its optimizing build when that
// build is in the cache (native_cc_later queued it)
fn native_swap_later(cd &CompiledDef, ps &NParSite, src string) {
	k := fnv1a.sum64_string(src + native_cflags)
	key := '${k:016x}'
	root := os.join_path(os.cache_dir(), 'cx-native')
	s := NSwap{
		key: key
		k:   k
		lib: os.join_path(native_unit_dir(root, key), '${key}${dl.get_shared_library_extension()}')
		job: os.join_path(native_jobs_dir(root), '${key}.${os.getpid()}.cc.job')
		cd:  unsafe { cd }
		ps:  unsafe { ps }
	}
	g_native_sw_mu.lock()
	g_native_sw << s
	if !g_native_sw_on {
		g_native_sw_on = true
		spawn native_swap_watch()
	}
	g_native_sw_mu.unlock()
}

// native_swap_watch swaps each waiting function whose optimizing build is in
// place; a build that ended with no library (the compiler failed, its job
// file is gone) leaves the tcc build in place. It ends when nothing waits.

// native_programs_dropped lets the swap list go of the defs and [par] sites of
// the programs that have ended (cx-core-code#400 P2): the corpus runner calls
// it at a case's teardown, beside compiled_caches_reset. An entry keeps its
// key: when the optimized library lands, the built table takes it for a later
// load of the unit (native_swap_in), and no ended program's def is held
// minutes behind its end (a tcc-built def a load, 300 a case of a 300-def
// module, until the optimizing compiler caught up).
pub fn native_programs_dropped() {
	// the loader queue lets go of the ended programs' loads (cx-core-code#400,
	// DESIGN-400 addendum 1 step 2: after twelve cases the queue still held
	// 3,261 loads, each rooting its ended case's def and with it the case's
	// program — 6.7 MB a case — while the one loader built the 36th unit).
	// A key keeps its record, its source and one hold: it is built still,
	// and a later load of it publishes from the built table.
	g_native_lq_mu.lock()
	for _, r0 in g_native_lq_keys {
		mut r := unsafe { r0 }
		for w in r.waiters {
			mut wh := w.hold
			if r.held {
				wh.release()
			} else {
				r.hold = wh
				r.held = true
			}
			if w.post {
				C.atomic_fetch_sub_u64(voidptr(&g_native_loads), 1)
			}
		}
		r.waiters = []NWait{}
	}
	g_native_lq_mu.unlock()
	g_native_sw_mu.lock()
	for i in 0 .. g_native_sw.len {
		g_native_sw[i] = NSwap{
			key: g_native_sw[i].key
			k:   g_native_sw[i].k
			lib: g_native_sw[i].lib
			job: g_native_sw[i].job
		}
	}
	g_native_sw_mu.unlock()
}
fn native_swap_watch() {
	for {
		time.sleep(50 * time.millisecond)
		mut ready := []NSwap{}
		g_native_sw_mu.lock()
		mut rest := []NSwap{}
		for s in g_native_sw {
			if os.exists(s.lib) {
				ready << s
			} else if os.exists(s.job) {
				rest << s
			} else if os.exists(s.lib) {
				// renamed into place between the two looks
				ready << s
			} else if native_trace {
				native_tr('cx-native: no optimized build of ${s.key}: the tcc build stays')
			}
		}
		unsafe {
			g_native_sw = rest
		}
		done := rest.len == 0
		if done {
			g_native_sw_on = false
		}
		g_native_sw_mu.unlock()
		for s in ready {
			native_swap_in(s)
		}
		if done {
			return
		}
	}
}

fn native_swap_in(s NSwap) {
	f := native_dlsym(s.lib) or {
		if native_trace {
			native_tr('cx-native: swap of ${s.key} failed: ${err}')
		}
		return
	}
	// a later load of the key takes the optimized function (cx-core-code#400)
	native_built_put(s.k, f, 2)
	if !isnil(s.cd) {
		mut cd := unsafe { &CompiledDef(s.cd) }
		g_native_mu.lock()
		C.atomic_store_u64(voidptr(&cd.native.f), u64(f))
		cd.native.tier = 3
		g_native_mu.unlock()
	} else if !isnil(s.ps) {
		mut ps := unsafe { s.ps }
		g_native_pw_mu.lock()
		if ps.state == 2 && !isnil(ps.wf) {
			// a worker is found by its function (native_par_site_of): the
			// old one stays found for the calls still in it
			if u64(ps.wf) in g_native_pw_sites {
				g_native_pw_sites[u64(f)] = ps
			}
			ps.wf = f
		}
		g_native_pw_mu.unlock()
	}
	if native_trace {
		native_tr('cx-native: swapped ${s.key}')
	}
}

// native_ran_opt: the trace's line for a def's first answer from the
// optimizing build swapped in for tcc's (NativeSlot.tier 3)
@[noinline]
fn native_ran_opt(cd &CompiledDef) {
	mut cdm := unsafe { &CompiledDef(cd) }
	if !cdm.native.ranopt {
		cdm.native.ranopt = true
		native_tr('cx-native: ran optimized ${cdm.native.key:016x}')
	}
}

fn native_dlsym(lib string) !voidptr {
	h := dl.open_opt(lib, dl.rtld_now)!
	return dl.sym_opt(h, 'cxn_main')!
}

fn native_load(src string) !voidptr {
	f, _ := native_load_x(src)!
	return f
}

// native_load_x finds, builds and loads the unit's function, and answers it
// with its tier: 1 built by tcc (the run-time tier's first build), 2 the
// optimizing compiler's library or the image's linked function
fn native_load_x(src string) !(voidptr, int) {
	mut hold := NDrainHold{}
	return native_load_xh(src, mut hold)
}

// native_load_xh is native_load_x under its caller's hold (native_build),
// let go when the optimizing compiler starts: from there its shell lands the
// library whether this process lives or not (cx-core-code#363).
// A unit this process has built or loaded already answers from the built
// table (native_built_get), with no compile, no file and no dlopen
// (cx-core-code#400: twelve corpus cases of one module compiled its 300
// units twelve times over, 3,600 in-memory builds).
fn native_load_xh(src string, mut hold NDrainHold) !(voidptr, int) {
	k := fnv1a.sum64_string(src + native_cflags)
	if b := native_built_get(k) {
		hold.release()
		if native_trace {
			native_tr('cx-native: ${k:016x} built in this process (tier ${b.tier})')
		}
		return b.f, b.tier
	}
	f, tier := native_load_xk(src, k, mut hold)!
	native_built_put(k, f, tier)
	return f, tier
}

// native_load_xk is native_load_xh past the built table: K is the unit's key
fn native_load_xk(src string, k u64, mut hold NDrainHold) !(voidptr, int) {
	if f := native_aot_find(k) {
		if native_trace {
			native_tr('cx-native: linked ${k:016x}')
		}
		return f, 2
	}
	key := '${k:016x}'
	if native_emit_dir != '' {
		os.mkdir_all(native_emit_dir)!
		os.write_file(os.join_path(native_emit_dir, '${key}.c'), src)!
		native_seeds_write()!
		native_recs_write()!
	}
	ext := dl.get_shared_library_extension()
	// the libraries sit in the unit's shard of the cache (cx-core-code#359:
	// native_unit_dir)
	dir := os.join_path(os.cache_dir(), 'cx-native')
	udir := native_unit_dir(dir, key)
	lib := os.join_path(udir, '${key}${ext}')
	tlib := os.join_path(udir, '${key}.tcc${ext}')
	// a pack holding the unit's optimized build loads before its own library:
	// the batch's units share one image (cx-core-code#394); a unit no pack
	// holds is noted for the pack this process's exit queues
	if native_emit_dir == '' && native_pack_on() {
		if f := native_pack_find(dir, udir, key, ext) {
			hold.release()
			return f, 2
		}
		native_pack_note(dir, udir, key, src)
	}
	// the optimizing compiler's library, when the cache holds it, is the one
	// to load whatever built it — a load the exit does not wait for: nothing
	// lands from it (hold)
	if os.exists(lib) {
		hold.release()
		if native_trace {
			native_tr('cx-native: ${lib}')
		}
		return native_dlsym(lib)!, 2
	}
	mut tdir := native_tcc_dir()
	// tcc's builds have the exit drain's own count (cx-private#2089); the
	// hold is the optimizing compiler's, until it starts
	if tdir != '' {
		hold.release()
	}
	// cx carries libtcc: the tier's first build is in memory (no library
	// file, no signature, no dlopen: native_tcc_mem, cx-private#2088); a unit
	// it cannot build or resolve goes to the optimizing compiler below
	if tdir != '' && native_tcc_mem_on() {
		if f := native_tcc_mem(tdir, key, src) {
			// the load line every trace reader counts (a 'cx-native: ' line
			// naming the unit under the cache): no file is behind this one
			if native_trace {
				native_tr('cx-native: ${os.join_path(udir, key)}.tcc in memory')
			}
			os.mkdir_all(udir) or {}
			native_cc_later(dir, key, src, lib, ext)
			return f, 1
		} else {
			if native_trace {
				native_tr('cx-native: tcc failed, cc builds ${key}: ${err}')
			}
		}
		tdir = ''
	}
	// the tcc build the cache holds loads with nothing written
	if tdir != '' && os.exists(tlib) {
		if native_trace {
			native_tr('cx-native: ${tlib}')
		}
		// a tcc library that does not load (one a build before the load
		// check below put in the cache) is dropped and the unit built again
		if f := native_dlsym(tlib) {
			native_cc_later(dir, key, src, lib, ext)
			return f, 1
		}
		os.rm(tlib) or {}
	}
	os.mkdir_all(udir)!
	// the tcc build of one unit runs in one process at a time; a process that
	// waited finds the library the other built (cx-private#2088: the unit is
	// built and signed once, not once per process that wanted it)
	mut ulock := NativeLock{}
	defer {
		ulock.release()
	}
	if tdir != '' {
		ulock = native_unit_lock(k)
		if os.exists(lib) {
			if native_trace {
				native_tr('cx-native: ${lib}')
			}
			return native_dlsym(lib)!, 2
		}
		if os.exists(tlib) {
			if native_trace {
				native_tr('cx-native: ${tlib}')
			}
			if f := native_dlsym(tlib) {
				native_cc_later(dir, key, src, lib, ext)
				return f, 1
			}
			os.rm(tlib) or {}
		}
	}
	// a tcc build is in flight from its source written to this return (after
	// the source's removal below): the exit drain waits for it (cx-private#2089);
	// an optimizing build is held until its compiler starts (hold)
	counted := tdir != '' && native_drain_enter()
	defer {
		if counted {
			C.atomic_fetch_sub_u64(voidptr(&g_native_inflight), 1)
		}
	}
	cfile := os.join_path(dir, '${key}.${os.getpid()}.c')
	native_src_pending_add(cfile)
	os.write_file(cfile, src) or {
		native_src_pending_drop(cfile)
		return err
	}
	defer {
		native_src_pending_drop(cfile)
		if os.getenv('CX_NATIVE_KEEP') == '' {
			os.rm(cfile) or {}
		}
	}
	if tdir != '' {
		if native_trace {
			native_tr('cx-native: ${tlib}')
		}
		tmp := os.join_path(udir, '${key}.${os.getpid()}.tcc${ext}')
		t0 := time.ticks()
		native_tcc_build(cfile, tmp) or {
			os.rm(tmp) or {}
			// the program ended while this build waited for a sign slot: no
			// build, and no optimizing one in its place (cx-private#2089)
			if native_exiting() {
				return err
			}
			// a unit tcc cannot build (none of the subset's is known)
			// goes to the optimizing compiler
			if native_trace {
				native_tr('cx-native: tcc failed, cc builds ${key}: ${err}')
			}
			tmp0 := os.join_path(udir, '${key}.${os.getpid()}${ext}')
			native_cc_build(cfile, tmp0, lib, mut hold) or {
				os.rm(tmp0) or {}
				return err
			}
			if native_exiting() {
				return error('cx-native: the program ended')
			}
			return native_dlsym(lib)!, 2
		}
		os.rename(tmp, tlib)!
		if native_trace {
			native_tr('cx-native: tcc built ${key} in ${time.ticks() - t0} ms')
		}
		// the program ended while tcc ran: the unit is in the cache for the
		// next run, and nothing loads it into a process that is exiting
		if native_exiting() {
			return error('cx-native: the program ended')
		}
		// a unit tcc builds but that does not load goes to the optimizing
		// compiler too: tcc has no __builtin_mul_overflow / _add_ / _sub_
		// (the owned-limb lane's) nor __builtin_fma (RULING FMA-1 (a)), and
		// leaves them undefined in the library, which dlopen (RTLD_NOW)
		// refuses — pi-digits' bigint unit under CX_NATIVE=sync answered
		// nothing natively (native_bop_host_test on a V tree with
		// thirdparty/tcc). The library is loaded where the cache keeps it, as
		// before (efc8d329 loaded it under its temp name and renamed it after:
		// two set tests then waited in dyld's dlopen on box-p), and dropped
		// when it does not load.
		f := native_dlsym(tlib) or {
			os.rm(tlib) or {}
			if native_trace {
				native_tr('cx-native: tcc build does not load, cc builds ${key}: ${err}')
			}
			tmp1 := os.join_path(udir, '${key}.${os.getpid()}${ext}')
			native_cc_build(cfile, tmp1, lib, mut hold) or {
				os.rm(tmp1) or {}
				return err
			}
			if native_exiting() {
				return error('cx-native: the program ended')
			}
			return native_dlsym(lib)!, 2
		}
		native_cc_later(dir, key, src, lib, ext)
		return f, 1
	}
	if native_trace {
		native_tr('cx-native: ${lib}')
	}
	tmp := os.join_path(udir, '${key}.${os.getpid()}${ext}')
	native_cc_build(cfile, tmp, lib, mut hold) or {
		os.rm(tmp) or {}
		return err
	}
	// the program ended while cc ran: the unit is in the cache for the next
	// run, and nothing loads it into a process that is exiting
	if native_exiting() {
		return error('cx-native: the program ended')
	}
	return native_dlsym(lib)!, 2
}

// ── C generation ────────────────────────────────────────────────────────────

struct NLoop {
mut:
	// rflags / rks: per loop name, the flag of S6's rotation by one
	// (cx-private#2120 addendum 5: lr<k>_<i>, '' none) and its count K's C
	// value — the [continue] rotates the name's first K items in place
	// with no guard when the flag holds
	rflags []string
	rks    []string
	id    int
	rt    &NTy = unsafe { nil }
	slots []int
	types []&NTy
	// mk: the arena mark taken at the loop's entry ('' when a loop name's
	// shape is not one native_ty_compact copies): every [continue] gives
	// back what its step built, its values copied past the release
	mk string
	// bq: the name of the loop's step measure, read from its arena at the
	// entry (NArena.step) and raised to four times the loop values' size at
	// a compaction ('' : native_compact_bytes — a fold's rounds)
	bq string
	// key, empty: the loop node's identity (NGen.lhint) and, per loop name,
	// whether its initial value is the empty literal `[]`
	key   string
	empty []bool
	// ob: the opaque list's length at the loop's entry ('' when no loop
	// name is opaque and the round makes no effect call): every [continue] trims the list back to it and puts
	// the opaque names' values again, so a long loop holds its live opaque
	// values only, not every round's (cx-private#2046 item I)
	ob string
	// hosts0: the host sites at the loop's entry — a [continue] after a
	// step that made host calls, with a loop name that is or holds a
	// string, releases every round (loop_compact's force, cx-private#2052)
	hosts0 int
	force  bool
	// lflags: per loop name, the flag that says the state is the loop's
	// own ('' when it is not proven so; cx-private#2051) — 0 at the loop's
	// entry, 1 after every [continue]
	lflags []string
	// iflags: per loop name, the flag that says its array is the loop's own
	// and is rearranged in place (loop_inplace, cx-private#2120 S1; '' : not
	// proven) — 0 at the entry; at a [continue] 1 when the join's in-place
	// arm was generated, 0 when the value is anything else
	iflags []string
	// post: C statements run after a release (loop_compact) — a fold's
	// string buffer lived in what the release gave back (gen_fold_srec)
	post string
}

// NSRec is a fold's record accumulator kept in C variables (gen_fold_srec,
// https://github.com/cx-home/cx-private/issues/2052): vars the fields' C
// variables, ty the record's shape, tail the step's answer (the record
// literal the step ends on), reads the member reads of each field the step
// generated (the tail's own append not counted), done once the tail assigned
// the fields; bp / bc / bf the string buffer's C variables (its bytes, its
// capacity, its fill), bh the header a field no other read holds is seen
// through, bi the field the tail appends to (-1 none), reuse whether that
// field's header is bh.
@[heap]
struct NSRec {
mut:
	vars  []string
	ty    &NTy = unsafe { nil }
	tail  voidptr
	reads []int
	done  bool
	bp    string
	bc    string
	bf    string
	bh    string
	bi    int = -1
	reuse bool
	// mk: the fold's arena mark, taken again after every buffer the fold
	// allocates — the buffer sits below it, so a release neither frees nor
	// copies the text
	mk string
}

// CX_NATIVE_SREC=0: a fold's record accumulator is a record allocated every
// step, as before gen_fold_srec (the A/B arm of its cost test)
const native_srec_off = os.getenv('CX_NATIVE_SREC') == '0'

// CX_NATIVE_REC_VALUE (https://github.com/cx-home/cx-private/issues/2120,
// S3 small answers by value; on unless CX_NATIVE_REC_VALUE=0, which is the
// code before it — the A/B arm of RULING LEVERS-ALL): (a) a self call whose answer is a record of plain
// numbers gives the callee's garbage back in the open — the bump's cur and
// left saved in two locals before the call and set back after it when the
// bump is still in the same chunk and no node was given to the arena meanwhile
// (else the garbage waits for the enclosing round's release, as any other) —
// in place of ctx->mark / ctx->release; the record's words go to the caller's
// stack words when the [?let] name it is bound to is read by member only, else
// to an inline bump of the arena (rec_value_call); (b) [$max (A, B, …)] /
// [$min (A, B, …)] over a literal of ints is compares, no array built
const native_rec_value_on = os.getenv('CX_NATIVE_REC_VALUE') != '0'

// CX_NATIVE_LEAF_OPEN (https://github.com/cx-home/cx-private/issues/2120 S9,
// the leaf in the open; on unless =0, which is the code before it): a self
// call that gives its callee's garbage back in the open (rec_value_call) counts
// as allocating nothing for its [?loop]'s no-mark rule (S1's lz<k>) — a node
// loop whose turns rearrange in place and make only such calls takes no mark
// at its entry (fannkuch-redux's node loop: one ctx->mark per tally call)
const native_leaf_open_on = os.getenv('CX_NATIVE_LEAF_OPEN') != '0'

struct NGen {
mut:
	// nops: the native operations generated (an operator, a logic form, a
	// loop, a path, a cast, a match, a builtin answered in the unit) — read
	// against hosts.len by the host-bound rule (native_host_bound, #371)
	nops int
	// kops: nops less what an abandoned try counted (NSnap restores it, as
	// the call_d / sub-call / fold rollbacks do) — the operations the unit
	// keeps, read per loop by the loop rule (lhb)
	kops int
	// lhb: the first loop whose body holds at least as many calls to refused
	// defs through the evaluator as native operations (gen, native_loop_hb):
	// the unit is host-bound (https://github.com/cx-home/cx-core-code/issues/473 S2)
	lhb string
	// lsrc: the innermost comprehension's generator sources (each step's
	// expression and its kids: a range's bounds are generated alone), whose
	// operations are not its body's; lsops: the operations they generated
	// (gen, counted once at the outermost source node); insrc: inside one
	// (lsrc from index lsb on are the innermost comprehension's)
	lsrc  []voidptr
	lsb   int
	lsops int
	insrc int
	// wjn: set by gen_wjoin around its site's gen_eff_vals — the site's NHost.jname
	// (native_wjoin_tag and the slice, chunks and join defs' names)
	wjn string
	// nores_node: the [?let] value whose name nothing reads, while gen_let
	// generates it (NHost.nores, set by gen_eff_vals for that very call)
	nores_node voidptr
	// pgs: the collections a [?let] bound (gen_let), each a place-holder line
	// `/*cxpg<i>*/` in the C after its binding; pgp: the bound slot (absolute)
	// to its pgs index while the let's scope is generated; pgu: the indices an
	// 'eff' site took (gen_eff_vals: the slot an argument, or a field of a
	// record-literal argument). native_gen_q fills a taken place-holder with a
	// 'pgive' site's call and drops the others
	// (https://github.com/cx-home/cx-platform-store/issues/99, lever LA)
	pgs []NPGive
	pgp map[int]int
	pgu []int
	// lhint: a loop name whose initial value is `[]` (typed the empty tree)
	// and that a [continue] gives an array of a shape: that shape, keyed
	// '<loop node>:<name index>' — the loop is generated again with the
	// name starting as an empty array of it (cx-private#1934)
	lhint map[string]&NTy
	b      strings.Builder = strings.new_builder(4096)
	tmp    int
	st     map[int]&NTy
	ok     bool = true
	loops  []NLoop
	ds     &Scope = unsafe { nil }
	prog   &ProgramState = unsafe { nil }
	// cap: the triggering call's captured bindings (a lambda's), read before
	// the defining scope as the compiled tree's .free reads them
	cap    &map[string]cx.Node = unsafe { nil }
	soff   int
	nslots int
	frees  []NFree
	fslot  map[string]int
	ftys   []&NTy
	// fnote: an int free name's C variable -> the value its scope held when
	// the unit was generated (a module's [?const], a program's binding): the
	// divisor a division or modulus is specialised for behind a test of the
	// variable (gen_builtin's 'idiv' / 'mod' arm, cx-private#2052). A note is
	// a guess, never a fact: the test reads the value of the call
	fnote  map[string]i64
	depth  int
	why    string
	fid    int
	tdecl  []string
	// the def being generated: a call of it with its own argument shapes is
	// a C call of the function itself, typed by its noted answer (rhint)
	root   voidptr
	rsig   []&NTy
	self_rt &NTy = unsafe { nil }
	selfs  int
	// host: a walker-hosted run's evaluating frame (its free names read
	// there first); hnames: the call names made at depth 0 there
	host   &MatchEnv = unsafe { nil }
	hnames []string
	// sdecl: file-scope declarations (string literals' bytes, helpers)
	sdecl  []string
	// helpers: the file-scope helper functions already declared
	helpers map[string]bool
	// hosts: the host call sites generated (ctx->hcall's ids)
	hosts []NHost
	// inl: the compiled defs being inlined, outermost first — a call of one
	// of them again (a recursion through pure defs) is a host call, never a
	// second inline (cx-private#1995)
	inl []voidptr
	// finl: the generation was refused inside an inlined callee (fail)
	finl bool
	// odef: the generation read another def — began an inline of a callee
	// (its text is no part of the mark's key) or read a callee's noted answer
	// (rhint_of: a shape this process's runs noted, or none yet in a first
	// process) — so a refusal may not hold in a later process: no cache mark
	// (https://github.com/cx-home/cx-core-code/issues/473: connector 75's
	// c--attr refused 'match_ on o' on a callee's answer not yet noted in
	// the first process, host-bound in the next ones; c--same-origin lost its
	// unit the same way)
	odef bool
	// fname / narg / nfree: the C function being generated and its argument
	// counts (cxn_main's macros; a sibling's numbers) -- a self call's target
	fname string = 'cxn_main'
	narg  string = 'CXN_NARG'
	nfree string = 'CXN_NFREE'
	// subs: the sibling functions of this unit (gen_sub_call), shared by
	// every generator of the unit
	subs &NSubs = unsafe { nil }
	// owned: the slots (absolute) holding a fold's accumulator the fold owns
	// (reduce_fold, cx-private#1934 lever 4): a put over one writes in
	// place. own_acc: the reads reduce_owned accepted; own_reads / own_ok:
	// the reads of an owned slot generated and those among them accepted —
	// a fold whose counts differ (the accumulator reached a call made
	// through the evaluator) is generated plain again
	owned     []int
	own_acc   map[voidptr]bool
	own_reads int
	// loop_owned: a [?loop] name's slot (and an inlined def's parameter
	// bound to it) -> the C flag that is 1 once the loop's state is the
	// loop's own (loop_fresh, loop_reads_once; cx-private#2051): a fold
	// whose init it is copies the init while the flag is 0 only
	loop_owned map[int]string
	// loop_inpl: a [?loop] name's slot (and an inlined def's parameter bound
	// to it) -> the C flag that is 1 once the name's array is the loop's own
	// and may be rearranged where it lies (loop_inplace; cx-private#2120 S1);
	// inpl_joins: the joins (their item sequences) that may rearrange it —
	// the name's next value at a [continue]; inpl_hit: gen_join_slices
	// generated such a join's in-place arm
	loop_inpl  map[int]string
	inpl_joins map[voidptr]bool
	inpl_hit   bool
	// inpl_calls: the calls that read such a name as an argument -> its
	// flag, turned to 0 after a call whose answer may hold the array
	inpl_calls map[voidptr]string
	// fresh_join: the answer of the join gen_join_slices generated last as a
	// new array; fresh_par: an inlined def's parameter (slot) bound to such
	// an answer and read once in the callee — a loop whose name starts from
	// it owns the array from its first round (cx-private#2120 S1 (4): the
	// odd leaf's [\$flips [\$rotate \$p 2 1]])
	fresh_join voidptr
	fresh_par  map[int]bool
	// fj / fpar_fj (cx-private#2120 S10 part 2): the last fresh join's
	// allocation line (its place in b, padded to be rewritten in place) and,
	// per fresh_par parameter, the line of the join it is bound to — a loop
	// of flips' shape owning that array writes the join into its stack block
	fj      NFj
	fpar_fj map[int]NFj
	// lip_skip: the in-place joins' text (start / end pairs in b): their fast
	// arms allocate nothing and their join-as-before arm's allocation is
	// what the loop's guarded carry gives back (S1 (3))
	lip_skip []int
	// lip_mk: an in-place flag -> its loop's mark ('' : none) — the loop's
	// join-as-before arm takes the mark late when the loop took none (lz<k>)
	lip_mk map[string]string
	// rvstack: the self call bound by the [?let] being generated whose name
	// is read by member only — its record goes to the caller's stack words
	// (native_rec_value_on (a))
	rvstack voidptr
	// rfor: a counted [?for]'s variable (absolute slot) while its body is
	// generated -> the comprehension, the generator's step and the epoch the
	// loop's every run counts up (cx-private#2120 S11b: gen_rot_carry)
	rfor map[int]NRFor
	// rhq: the counted [?for] whose carried rotation is checked once before
	// its loop (gen_for_hoisted, cx-private#2120 S11c-1) — read by its
	// range arm (rc_open) and consumed there; rhq_used counts the self-call
	// arguments that took the hoisted block; rhz_off: the comprehension
	// generated as its entry check's else arm (no carry, no hoist)
	rhq      NRHq
	rhq_used int
	rhz_off  voidptr
	// rbv: the rec-by-value calls' text (start / end pairs in b) whose answer
	// goes to the caller's stack words — the callee's bump given back, no
	// allocation left in the caller (S11c-2)
	rbv []int
	// lcr: a [?loop]'s release blocks (loop_compact at its [continue]s), as
	// start / end offsets in b keyed by the loop's id — blanked when the
	// loop's body allocates nothing (loop_alloc_free)
	lcr map[int][]int
	// lint: an opaque name a [?loop] compares with one of its int names,
	// read once in the int shape before the loop's head (loop_hoist_ints):
	// the name's absolute slot -> the C temporary its reads in the loop take
	lint      map[int]string
	// own_names: the slot (absolute) of a name holding a fresh number of its
	// own -> the region its reads are counted in (the loop's body, the
	// [?let]); an operator or [$idiv] whose operand is its last read in the
	// round builds in the name's limb buffer (cx-private#2052, gen_own_name)
	own_names map[int]&CN
	own_ok    int
	// bcat: the `(…)` literal that is a bytes:concat call's one argument, while that call's
	// argument is generated; bcat_hit: gen_spliced answered it as its spliced [par] map's
	// native array (no 'seq' site) — the concat's site is then marked (native_host_bcat)
	bcat     voidptr
	bcat_hit bool
	// sink: the comprehension a [$sum …] reads whole (gen_builtin): gen_for
	// folds its yields into one number instead of collecting them; sunk: it
	// did (its answer is the sum, not the collection)
	sink voidptr
	// fsink: the comprehension a [$first …] reads whose bound is one ([take
	// 1]; gen_builtin): gen_for answers its first yield as the loop makes it
	// and ends the loop there, no collection built (sunk as a sum's;
	// https://github.com/cx-home/cx-private/issues/2052, fasta's draw)
	fsink voidptr
	// keepf: the comprehension a [$count …] reads whole (gen_builtin); keepn:
	// while gen_for generates that comprehension's yield, the yield's node —
	// its own call's err is kept beside the items (NHost.keep,
	// cx-core-code#305)
	keepf voidptr
	keepn voidptr
	// piece 2 of cx-core-code#305: keepc — the comprehension an item
	// consumer keeps for (gen_kept_consumer: [$first] / [$last] / [$nth] /
	// [$str-join], a held [$sum]), keepw its depth; nkeep — the keep sites
	// generated; kst — the kept comprehension whose yield is being generated
	// (its C counters, which the keep sites write); kept — the one gen_for
	// just generated with a keep site in it, for its consumer
	keepc voidptr
	keepw int
	nkeep int
	kst   NKept
	kept  NKept
	// fresh: the text temporaries a host site answered (gen_host_vals), each
	// with the loop depth (lpn) it was made at — one read as an argument of a
	// later host site at the same depth is that site's to drop (NHost.drop,
	// https://github.com/cx-home/cx-private/issues/2052); a [?let] or any slot
	// copies it into a slot variable, so a value read twice is never the temp
	fresh map[string]int
	// piece 3 of cx-core-code#305 (the issue's last paragraph): kspine — the
	// nodes of a kept comprehension's yield an err passes up through to the
	// yield (keep_spine: the walker's call of an err is the err, ERR-PROP-1);
	// kseff — the yield holds one effect call, the only keep site below it
	// (else a value that may be an err narrowed there keeps: 'narrow'); kskip
	// — the yield's skip label; nkskip — the keep sites below the held value
	// generated (each jumps to kskip)
	kspine map[voidptr]bool
	kseff  bool
	kskip  string
	nkskip int
	// mapfor: the loop of the [?map] being generated (its map_as_for, or the
	// [par] worker's copy of it): its yields are the map's items, so an array
	// yielded is one item, as the walker's map answers it (piece 3 of family
	// C, cx-private#2046: mandelbrot's rows, a row of floats per item)
	mapfor voidptr
	// lpn: the loop nodes (a comprehension, a loop, a fold, a sequence step,
	// a map) being generated around the current node (gen)
	lpn  int
	// parfb: the [par] maps whose compiled-tree par_map fallback
	// gen_map_loop_or_par generated as a 'cn' host site (their node) — a
	// unit with an effect call refused for one of them is tried again with
	// g_native_gen_nohost set (cx-private#1934: binary-trees' top-level form)
	parfb []voidptr
	sunk  bool
	// psegs: the segments' shapes of the [par] map site gen_par_native is
	// asked for over a literal source of several shapes (gen_map_par_segs)
	psegs []&NTy
	// csink: the comprehension a [\$count …] is the argument of (gen_builtin):
	// a yield of a slot's native value adds one to a counter, no item kept
	// (cx-private#2121 S3)
	csink voidptr
	// rsink / rfold: the comprehension a fused fold call reads whole
	// (gen_fold_fuse, cx-private#2120 S11a): gen_for folds each yield into
	// the call's accumulators (fold_step) and keeps no item; presub: the
	// callee's fold nodes, each answered by its accumulator while the
	// callee's body is generated
	rsink  voidptr
	rfold  &NFold = unsafe { nil }
	presub map[voidptr]string
	// rip_puts / rip_snaps / rip_on / rip_var: an owned fold whose items are
	// records writes a put's record literal into the record it replaces
	// (reduce_owned's NRip proof; cx-private#1934 records in place): the put
	// CNs and the record each must not be, the [?let] gets whose names only
	// read members, the folds generating in that mode, and the C temp
	// holding each such name's record
	rip_puts  map[voidptr]NRipPut
	rip_folds map[voidptr]bool
	rip_snaps map[voidptr]bool
	rip_on    map[voidptr]bool
	rip_var   map[voidptr]string
	// rip_done: the last fold generated with its records in place (a
	// comprehension over its answer may write its yields into the items)
	rip_done voidptr
	// rip_inplace: the last gen_rip_yield wrote the item's own record
	rip_inplace bool
	// gcol: the group whose `$group/NAME` columns the code being generated
	// reads — gen_for_group_bind's keys and yield (cx-core-code#273)
	gcol &NGcol = unsafe { nil }
	// neff / ncatch (cx-private#2047): the 'eff' host sites generated and the
	// catching forms ([?match], [?else], an err test) — a unit with both is
	// refused, so an err an effect answers is never caught where the native
	// run ends with it (the design §1, errors case (ii))
	// ljinl: the line joins (gen_ljoin) generated inside an inlined callee —
	// the unit's effect sites a refusal can give back (g_native_gen_noljinl)
	ljinl int
	neff   int
	ncatch int
	// hold: above 0 while a value the walker holds as an item is generated —
	// a [?for]'s yield, an item of a `(…)` / `[…]` literal, a value of a
	// record literal. An err there is an item of the walker's answer, not the
	// run's answer, so errors case (ii) would end the run where the walker
	// goes on: an 'eff' site generated under it refuses the unit
	// (cx-private#2047: [$count [?for [in $i [$range 1 2]]
	// [yield [$io:open "/nonexist/z" "r"]]]] is 2 on the walker, and the
	// native run ended with the open's err). An opaque answer of a host site
	// generated under it may be an err, kept as the item (gen_host_vals,
	// NTy.merr; cx-core-code#304); hnode: the held value's own node (a
	// [cast TEXT :int] that is the item itself answers in that shape too);
	// cur: the node gen is generating (a host site generated while cur is
	// hnode is the held value's own call: an answer of any native shape and an
	// argument that may be an err are taken there, NHost.perr)
	hold  int
	hnode voidptr
	cur   voidptr
	// fstep: above 0 while a [?reduce]'s step is generated (reduce_fold); hold
	// is 0 there, the step's answer being the next accumulator
	fstep int
	// srecs: the folds whose record accumulator is kept in C variables, by
	// the accumulator's slot (gen_fold_srec)
	srecs map[int]&NSRec
	// opq_hosts: a def's call through the evaluator reads its answer opaque
	// (native_gen_qx's second try of a unit with an effect call)
	opq_hosts bool
	// fnv: a [?let]-bound [?fn] value whose every read is a call of it,
	// inlined at each call (cx-private#2051); plit: an inlined call's
	// parameter slot bound to a literal argument, read as the literal
	fnv  map[int]&CN
	plit map[int]&CN
	// afut: the futures on threads generated (gen_async_thread), by their
	// [?let] slot (absolute): the handle and answer C names, the shape
	afut map[int]NAFut
	// lams / lcap / lcds (census item J, cx-private#2047): a [?fn] literal
	// passed to an inlined callee's parameter — keyed by the parameter's
	// absolute slot, it is inlined where the callee calls the parameter
	// (gen_lam_call); lcap: while a lambda body is inlined, its captured names
	// and the absolute slots holding them; lcds: each literal's compiled body
	lams map[int]NLam
	lcap map[string]int
	lcds map[voidptr]&CompiledDef
}

// NAFut is a future on a thread (gen_async_thread): its handle's and answer's
// C names and the answer's shape
struct NAFut {
	h string
	r string
	t &NTy = unsafe { nil }
}

// NLam is a [?fn] literal an inlined callee's parameter holds: its fn_val
// node, and the slot offset and scope of the body it was written in (its
// captured names are slots there)
struct NLam {
	cn   &CN    = unsafe { nil }
	soff int
	ds   &Scope = unsafe { nil }
}

// NRipPut is one put of an owned fold's step written in place: FOLD the
// fold's CN; CHECKS the [?let] gets (rip_snaps) whose records are read after
// the put at a member the put's literal does not copy from that same name —
// the put writes in place only when the record it replaces is none of them
// at run time, and allocates the record as before otherwise
struct NRipPut {
	fold   voidptr
	checks []voidptr
}

// NSubs is a generated unit's sibling functions (cx-private#2006): a
// recursive pure def called from native code, generated once per argument
// shapes as a static C function of the unit and called directly, its
// arguments and answer never converted to nodes.
@[heap]
struct NSubs {
mut:
	names map[string]string
	protos []string
	defs   []string
	n      int
	// psites: the unit's [par] map sites (gen_par_native), ctx->parw's ids
	psites []&NParSite
}

fn (mut g NGen) fail() (string, &NTy) {
	g.nok()
	return '0', nty(.never)
}

// nok refuses the generation. finl is set when the refusal may read more
// than the def's own tree and its signature: inside an inlined callee
// (whether a callee is inlined depends on its state in this process:
// compiled, native, its noted answer), after a free name was read (what the
// scope binds it to) or after a def's call through the evaluator was made
// (its answer read in the callee's noted shape) — the cache keeps no mark of
// such a refusal (native_rf_keeps, design-core473b 14:30 ET 12-17,
// https://github.com/cx-home/cx-core-code/issues/473)
fn (mut g NGen) nok() {
	if g.ok && (g.inl.len > 0 || g.frees.len > 0 || g.hosts.any(it.kind == '' && it.bname == ''
		&& it.op == '' && it.name != '')) {
		g.finl = true
	}
	g.ok = false
}

// t declares a fresh temporary of shape ty and answers its name.
fn (mut g NGen) t(ty &NTy) string {
	g.tmp++
	name := 't${g.tmp}'
	g.tdecl << '  ${ctype(ty)} ${name} = 0;'
	return name
}

// slot variables: one C variable per slot and shape suffix
fn (mut g NGen) sv(s int, ty &NTy) string {
	abs := s + g.soff
	if abs + 1 > g.nslots {
		g.nslots = abs + 1
	}
	return 'v${abs}_${ty.suffix()}'
}

fn (g &NGen) sty(s int) ?&NTy {
	return g.st[s + g.soff] or { return none }
}

fn (mut g NGen) set_sty(s int, ty &NTy) {
	g.st[s + g.soff] = ty
}

// ── change 16 (cx-examples#249): a held call signs its def at that call ──
// In a process with no shape in the cache, a def turned native after
// native_hot_runs answered runs, on the shape its first answer had: a call
// whose answer its caller holds (a [?let] binding's, an argument given
// straight to a def call) ran on the compiled tree in the meantime, its tree
// built as nested arrays — binary-trees' stretch tree, tree's first and
// largest call, then copied into check's arena (939–1,020 MB on the program's
// first run, 256 MB on the runs after it). Such a call, and a call that takes
// a held tree, signs the def at that call: generated under the def's noted
// answer, else under none (a def with no self call), else under each shape a
// held answer or a held tree's reader answers — the tree, an int, a float, a
// bool — the first that generates; the library is built on the calling
// thread and runs the call. A call whose answer is held signs only on a tree
// answer over scalar arguments (the answer it can hold, native_holdable). The
// shape is a hint as a learned one is: generation refuses a self call whose
// answer is not it, a bail forgets it (native_disk_seed_forget), and it is
// tried once a process; it is kept in the cache when the library is built.
// performance_budget.md §6.

// native_args_held: an argument is a held tree answer (lever 8b)
fn native_args_held(args []cx.Node) bool {
	for a in args {
		if a.is_native_held() {
			return true
		}
	}
	return false
}

// NGenOut is native_gen_at's answer as one value, the shape g_native_gen
// answers in.
struct NGenOut {
	src    string
	res    &NTy = unsafe { nil }
	frees  []NFree
	hnames []string
	hosts  []NHost
	psites []&NParSite
}

// NativeGenHook is native_gen_out's shape.
type NativeGenHook = fn (held bool, cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, takes_held bool) ?NGenOut

// g_native_gen is the native tier's generator in the link kit (native_try_x
// calls native_gen_call), set by cx_native_gen_install; nil when OUT does not
// link it: cx build links it for a closure that can make a compiled def (a
// [?def, [?fn, [?loop, [?reduce, [?for, [?yield or [?par), so an executable
// whose closure makes none links no generator, and a def it never has would
// run on the compiled tree, as when generation refuses (cx-private#2008).
__global g_native_gen = NativeGenHook(unsafe { nil })

fn native_gen_out(held bool, cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, takes_held bool) ?NGenOut {
	mut cdm := unsafe { &CompiledDef(cd) }
	src, res, frees, hnames, hosts, psites := native_gen_at(held, mut cdm, ds, cap, sig, prog, host,
		takes_held) or { return none }
	return NGenOut{
		src:    src
		res:    res
		frees:  frees
		hnames: hnames
		hosts:  hosts
		psites: psites
	}
}

// native_gen_try is native_gen_call's answer as one value
fn native_gen_try(held bool, mut cdm CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, takes_held bool) ?NGenOut {
	src, res, frees, hnames, hosts, psites := native_gen_call(held, mut cdm, ds, cap, sig, prog,
		host, takes_held) or { return none }
	return NGenOut{
		src:    src
		res:    res
		frees:  frees
		hnames: hnames
		hosts:  hosts
		psites: psites
	}
}

// native_gen_call is native_gen_at, through g_native_gen in the link kit.
fn native_gen_call(held bool, mut cdm CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, takes_held bool) ?(string, &NTy, []NFree, []string, []NHost, []&NParSite) {
	$if cx_kit ? {
		if isnil(g_native_gen) {
			return none
		}
		o := g_native_gen(held, cdm, ds, cap, sig, prog, host, takes_held) or { return none }
		return o.src, o.res, o.frees, o.hnames, o.hosts, o.psites
	} $else {
		return native_gen_at(held, mut cdm, ds, cap, sig, prog, host, takes_held)
	}
}

// native_gen_install sets g_native_gen: OUT's cx_code_fill calls it for a
// closure that can make a compiled def (native_gen_hook_symbols), the kit's
// weak fill (code_fill_every) always.
@[export: 'cx_native_gen_install']
fn native_gen_install() {
	$if cx_kit ? {
		g_native_gen = native_gen_out
		g_native_pw_gen = native_par_worker_src
	}
}

// native_gen_at is native_gen; for a held call (held) the shapes are tried
// as above, under g_native_mu. None leaves the def's noted answer as it was.
fn native_gen_at(held bool, mut cdm CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, takes_held bool) ?(string, &NTy, []NFree, []string, []NHost, []&NParSite) {
	if !held {
		return native_gen(cdm, ds, cap, sig, prog, host)
	}
	cdm.native.gtried = true
	rh0 := cdm.native.rhint
	rt0 := cdm.native.rtried
	mut tries := []&NTy{}
	if !isnil(rh0) {
		tries << rh0
	} else {
		tries << unsafe { &NTy(nil) }
		tries << nty(.tree)
		if takes_held {
			tries << nty(.i64_)
			tries << nty(.f64_)
			tries << nty(.bool_)
		}
	}
	mut scalars := true
	for t in sig {
		if t.k != .i64_ && t.k != .f64_ && t.k != .bool_ {
			scalars = false
		}
	}
	// whys: the reason each shape tried was refused, kept for the cache's
	// refusal mark (native_rf_mark) only when every shape was refused with
	// one and the shapes tried are the fixed guesses (no noted answer): a
	// shape that generated and was passed over here is no refusal of the def
	mut why := ''
	mut pure := isnil(rh0)
	for t in tries {
		cdm.native.rhint = t
		src, res, frees, hnames, hosts, psites := native_gen_q(cdm, ds, cap, sig, prog, host, true) or {
			if g_native_gen_why == '' {
				pure = false
			} else if why == '' {
				why = g_native_gen_why
			}
			continue
		}
		if !takes_held && (res.k != .tree || !scalars) {
			pure = false
			continue
		}
		cdm.native.rtried = rt0 || !isnil(t)
		cdm.native.gseed = isnil(rh0) && !isnil(t)
		if native_trace {
			native_tr('cx-native: signed at a held call nparam ${cdm.nparam} ${native_ty_seed(res)}')
		}
		return src, res, frees, hnames, hosts, psites
	}
	cdm.native.rhint = rh0
	cdm.native.rtried = rt0
	g_native_gen_why = if pure { why } else { '' }
	return none
}

// native_gen answers the C source of the def specialised on SIG, its result
// shape, and the free names it reads (passed after the arguments); none when
// its tree leaves the subset.
fn native_gen(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv) ?(string, &NTy, []NFree, []string, []NHost, []&NParSite) {
	return native_gen_q(cd, ds, cap, sig, prog, host, false)
}

// native_gen_q is native_gen; quiet traces no refusal (a shape a held call
// tries, change 16: the next shape is tried, and a def no shape generates
// learns its shape as before, its own refusals traced then)
fn native_gen_q(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, quiet bool) ?(string, &NTy, []NFree, []string, []NHost, []&NParSite) {
	g_native_gen_why = ''
	if sig.len != cd.nparam || isnil(cd.root) {
		return none
	}
	C.atomic_fetch_add_u64(voidptr(&g_native_gen_live), 1)
	defer {
		C.atomic_fetch_sub_u64(voidptr(&g_native_gen_live), 1)
	}
	// cx-private#2047: the second try of a unit with an effect call reads a
	// def's call through the evaluator opaque (g_native_gen_opq, set below)
	opq_hosts := g_native_gen_opq
	mut g := NGen{
		opq_hosts: opq_hosts
		ds:      unsafe { ds }
		prog:    unsafe { prog }
		cap:     if isnil(cap) || cap.len == 0 { unsafe { nil } } else { unsafe { cap } }
		nslots:  cd.nslots
		root:    voidptr(cd)
		rsig:    sig
		self_rt: cd.native.rhint
		host:    unsafe { host }
		subs:    &NSubs{}
	}
	mut pro := strings.new_builder(1024)
	for i, t in sig {
		g.set_sty(i, t)
		pro.writeln('  ${g.sv(i, t)} = ${dec('a[${i}]', t)};')
	}
	r, rt := g.gen(cd.root)
	// a reason set during the walk (a nested generation) is not this one's:
	// this generation names its own below, or none (native_rf_keeps)
	g_native_gen_why = ''
	if native_trace && g.ok {
		native_tr('cx-native: unit ${cd.sname} ops ${g.nops} hosts ${g.hosts.len} held ${cd.native.gheld} disk ${cd.native.gdisk} sig ${native_sig_hash(sig):016x}')
	}
	// #371 (RULING (DISPATCHER, DECIDE-1) 08:32 ET 12-08 (6)): a def whose body
	// has more host call sites than native operations is host-bound — each
	// step would pay the native call's marshalling and then the same builtin
	// search the compiled form makes (the connector's c--digits-from: one
	// $str-slice and one $str-contains a step, 2 operations and 3 sites, ran
	// 5,887 native calls slower than its compiled form). It gets no unit and
	// runs as the compiled form; a pure-compute unit keeps its gain.
	// CX_NATIVE_HOSTBOUND=0 is the off arm. In a built executable (native_aot)
	// the rule refuses exactly the units its image does not hold: the test
	// moves to where the unit's text is whole (hbaot, below). OUT generates a
	// def whose record it misses to find its unit in the image, and a refusal
	// here dropped a unit the --native-only training run (rule off) had
	// built: reverse-complement's main (https://github.com/cx-home/cx-core-code/issues/423)
	// cx-core-code#473 S2: or a loop whose body holds at least as many calls
	// to refused defs as native operations (NGen.loop_hb) — named by design
	// on the trace line, as the whole-def count is (S4: forced on with
	// CX_NATIVE_HOSTBOUND=0, connector row 75 costs +2.49 G instructions and
	// +6.4 MB against CX_NATIVE=0)
	// the even case (as many host call sites as native operations) is host-bound
	// for a running program, not for a build's training run (native_hb_even,
	// cx-core-code#472); a loop body's count (S2) holds in both, so a unit the
	// loop rule refuses files the plain mark, not the even one
	hbeven := !native_train && g.hosts.len > 0 && g.hosts.len == g.nops
	hbc := g.hosts.len > g.nops || g.lhb != ''
	hbtxt := if g.hosts.len > g.nops || (hbeven && g.lhb == '') {
		'host-bound (by design, cx-core-code#371): ${g.hosts.len} host call sites, ${g.nops} native operations'
	} else {
		'host-bound (by design, cx-core-code#371): ${g.lhb}'
	}
	hbaot := g.ok && native_hostbound_on && !g_native_hostbound_off && native_aot && hbc
	hbwhy := if hbaot { hbtxt } else { '' }
	if g.ok && native_hostbound_on && !g_native_hostbound_off && !native_aot && (hbc || hbeven) {
		g.why = hbtxt
		g.ok = false
		g_native_gen_hb = true
		g_native_gen_hbe = hbeven && !hbc
	}
	if g.ok && g.neff > 0 && g.ncatch > 0 {
		g.why = 'a catching form beside an effect call (cx-private#2047)'
		g.ok = false
	}
	// cx-private#2055: in a unit with an effect call, no site may leave the
	// run for a reason other than an error — a 'cn' site (the compiled tree
	// running a node the subset lacks, which bails where it cannot finish:
	// fasta's write, its fold over a [?fn] literal, after io:open acted) or a
	// def's call through the evaluator (an answer outside its noted shape).
	// After an effect such a bail cannot hand the def back to the walker, so
	// the def is refused whole and the walker runs it, its effects once.
	if g.ok && g.neff > 0 {
		mut shaped := false
		mut klv := false
		if native_trace {
			mut hl := []string{}
			for h in g.hosts {
				hl << '${h.kind}/${h.name}/${h.bname}/${h.op}${if h.kind == 'cn' { '/' + cn_desc(h.cn) } else { '' }}${if h.pre { ' pre' } else { '' }}'
			}
			native_tr('cx-native: effect unit hosts (opq ${opq_hosts}): ${hl.join(', ')}')
		}
		mut parh := false
		for h in g.hosts {
			// a site every run reaches before an effect acts (NHost.pre)
			if h.pre {
				continue
			}
			evc := h.kind == '' && h.bname == '' && h.op == '' && h.name != ''
			// a def's call read opaque leaves only on an err (cx-private#2047),
			// and one that may be an err never (NTy.merr)
			if evc && !isnil(h.rt) && h.rt.k == .opq && (!h.rt.errv || h.rt.merr) {
				continue
			}
			// a [?fn] value the compiled tree builds at a 'cn' site never
			// leaves the run (cn_fn_val_stays: cx-private#2048, family J — the
			// fabric client's respond handler beside its effect calls)
			if h.kind == 'cn' && cn_fn_val_stays(h) {
				continue
			}
			if h.kleave && !g_native_gen_nokleave {
				// an operator answer read in an int kind beside an opaque
				// operand (NHost.kleave): generated once more, read opaque
				shaped = true
				klv = true
				g.why = 'an effect call beside an operator (${h.op}) whose answer may be of another kind than its int operand\'s (cx-private#2047)'
				g.ok = false
				break
			}
			if h.kind == 'cn' || evc {
				shaped = shaped || evc
				parh = h.kind == 'cn' && voidptr(h.cn) in g.parfb
				g.why = 'an effect call beside a ${if h.kind == 'cn' { "compiled-tree node" } else { "call through the evaluator" }} (${if h.kind == 'cn' { cn_desc(h.cn) } else { h.name }}) that may leave the run (cx-private#2055)'
				g.ok = false
				break
			}
		}
		if !g.ok && g.ljinl > 0 && !g_native_gen_noljinl {
			if native_trace {
				native_tr('cx-native: line join inlined beside a site that may leave the run: generated once more with the join in its own def')
			}
			g_native_gen_noljinl = true
			defer {
				g_native_gen_noljinl = false
			}
			return native_gen_q(cd, ds, cap, sig, prog, host, quiet)
		}
		if !g.ok && parh && !g_native_gen_nohost {
			// once more, each [par] map with the serial native loop as its
			// fallback in place of the compiled tree's par_map (a native
			// worker that fails acted no effect: native_par_settle)
			g_native_gen_nohost = true
			defer {
				g_native_gen_nohost = false
			}
			return native_gen_q(cd, ds, cap, sig, prog, host, quiet)
		}
		if !g.ok && shaped && !opq_hosts {
			// once more, each such call read opaque (an opaque read leaves the
			// run only on an err, an error-class leave)
			g_native_gen_opq = true
			if a, b, c1, d, e, f := native_gen_q(cd, ds, cap, sig, prog, host, true) {
				g_native_gen_opq = false
				return a, b, c1, d, e, f
			}
			// the opaque-read generation does not compile: each operator beside
			// an opaque operand read in its int kind (g_native_gen_nokleave), as
			// before the kleave rule — a kleave unit in its int-read generation,
			// any other in its opaque-read one (cx-private#2047: fasta's top-level
			// form reads [$str:to-int …] opaque beside its effects, and its
			// [- $n 1] read opaque made [$range …] and the reduce over it
			// compiled-tree nodes beside its writes, refused)
			g_native_gen_opq = !klv
			g_native_gen_nokleave = true
			defer {
				g_native_gen_nokleave = false
				g_native_gen_opq = false
			}
			return native_gen_q(cd, ds, cap, sig, prog, host, quiet)
		}
	}
	if !g.ok || rt.k == .never {
		if native_trace && !quiet {
			mut sk := []string{}
			for t in sig {
				sk << t.key()
			}
			native_tr('cx-native: refused (${sk.join(', ')}) at ${g.why}')
		}
		// a refusal inside an inlined callee names no reason the cache keeps
		// (https://github.com/cx-home/cx-core-code/issues/473: connector 75's
		// c--same-origin was refused 'at for_ over o' in c--url-part, inlined
		// through c--origin-of, by a row-61 process, and generates in a row-75
		// one, where its callee is a host call)
		g_native_gen_why = if g.finl || (g.odef && native_refmark_odef) { '' } else { g.why }
		if g.why.starts_with('self call ') && g.why.ends_with(': no noted answer') {
			unsafe {
				mut m := &CompiledDef(cd)
				m.native.swait = true
			}
		}
		if native_strict_on && !quiet {
			native_fall_note(cd, 'refused at ${g.why}')
		}
		return none
	}
	if g.selfs > 0 && !ty_eq(rt, g.self_rt) {
		if native_trace && !quiet {
			native_tr('cx-native: refused: the answer ${rt.key()} is not the noted ${g.self_rt.key()}')
		}
		if native_strict_on && !quiet {
			native_fall_note(cd, 'refused: the answer ${rt.key()} is not the noted ${g.self_rt.key()}')
		}
		return none
	}
	mut sigall := sig.clone()
	for i in 0 .. g.frees.len {
		sigall << g.ftys[i]
	}
	if sigall.len > 32 {
		return none
	}
	g_native_gen_okf = (if g_native_gen_opq { 1 } else { 0 }) | (if g_native_gen_nohost { 2 } else { 0 }) | (if g_native_gen_nokleave { 4 } else { 0 })
	mut s := strings.new_builder(16384)
	native_unit_head(mut s)
	for d in g.sdecl {
		s.writeln(d)
	}
	for d in g.subs.protos {
		s.writeln(d)
	}
	for d in g.subs.defs {
		s.write_string(d)
	}
	s.writeln('#define CXN_NARG ${sig.len}')
	s.writeln('#define CXN_NFREE ${g.frees.len}')
	s.writeln('int cxn_main(const uint64_t* a, uint64_t* out, const cxn_ctx* ctx) {')
	for i in 0 .. g.nslots {
		s.writeln('  int64_t v${i}_i = 0; double v${i}_f = 0; int v${i}_b = 0; void* v${i}_p = 0;')
	}
	for d in g.tdecl {
		s.writeln(d)
	}
	s.write_string(pro.str())
	for i, fr in g.frees {
		slot := g.fslot['${u64(voidptr(fr.ds))}:${fr.name}']
		s.writeln('  v${slot}_${g.ftys[i].suffix()} = ${dec('a[${sig.len + i}]', g.ftys[i])};')
	}
	s.write_string(g.pg_fill(g.b.str()))
	s.writeln('  { uint64_t res_ = ${enc(r, rt)}; *out = res_; }')
	s.writeln('  return 0;')
	s.writeln('}')
	src := s.str()
	inimg := if hbaot {
		if _ := native_aot_find(fnv1a.sum64_string(src + native_cflags)) { true } else { false }
	} else {
		true
	}
	if !inimg {
		// a host-bound unit the image does not hold: refused as outside a
		// built executable, so OUT builds none at run time and tries the
		// def's next shape as before (cx-core-code#371, #423)
		g_native_gen_hb = true
		if native_trace && !quiet {
			mut sk := []string{}
			for t in sig {
				sk << t.key()
			}
			native_tr('cx-native: refused (${sk.join(', ')}) at ${hbwhy}')
		}
		if native_strict_on && !quiet {
			native_fall_note(cd, 'refused at ${hbwhy}')
		}
		return none
	}
	return src, rt, g.frees, g.hnames, g.hosts, g.subs.psites
}

// native_unit_head writes the C every generated unit opens with: the shapes,
// the ctx, the arena's allocation (a def's unit and a [par] map's worker unit)
fn native_unit_head(mut s strings.Builder) {
	// under tcc (the in-memory tier) a cx-owned prelude stands for the system
	// headers: the macOS SDK's <stdint.h>, <stdlib.h>, <string.h> and <math.h>
	// were preprocessed and tabled on every build, 2.37-2.49 MB of tcc scratch
	// a unit, on top of a cold run's [par] workers (cx-core-code#398, DESIGN-398
	// addendum 2: 0.98-1.37 MB with the prelude). It declares what the emitter
	// can write: the fixed-width types, the limits, and every libc / libm call
	// (a call missing here is an implicit declaration under tcc's -w — add it).
	// cc ("cc later") reads the headers as before.
	s.writeln('#ifdef __TINYC__')
	s.writeln('typedef signed char int8_t; typedef unsigned char uint8_t; typedef short int16_t; typedef unsigned short uint16_t;')
	s.writeln('typedef int int32_t; typedef unsigned int uint32_t; typedef long long int64_t; typedef unsigned long long uint64_t;')
	s.writeln('typedef __PTRDIFF_TYPE__ intptr_t; typedef unsigned __PTRDIFF_TYPE__ uintptr_t; typedef __SIZE_TYPE__ size_t;')
	s.writeln('#define INT64_MAX 0x7fffffffffffffffLL')
	s.writeln('#define INT64_MIN (-INT64_MAX - 1)')
	s.writeln('#define UINT64_MAX 0xffffffffffffffffULL')
	s.writeln('#define INT32_MAX 0x7fffffff')
	s.writeln('#define INT32_MIN (-INT32_MAX - 1)')
	s.writeln('#define NULL ((void*)0)')
	s.writeln('void* malloc(size_t); void* calloc(size_t, size_t); void* realloc(void*, size_t); void free(void*); void abort(void);')
	s.writeln('void* memcpy(void*, const void*, size_t); void* memset(void*, int, size_t); void* memmove(void*, const void*, size_t); int memcmp(const void*, const void*, size_t); void* memchr(const void*, int, size_t); size_t strlen(const char*);')
	s.writeln('double sqrt(double); double round(double); double floor(double); double ceil(double); double trunc(double); double fabs(double); double fmod(double, double); double pow(double, double); double fma(double, double, double);')
	s.writeln('#else')
	s.writeln('#include <stdint.h>')
	s.writeln('#include <stdlib.h>')
	s.writeln('#include <string.h>')
	s.writeln('#endif')
	s.writeln('typedef struct { int64_t n; uint64_t* d; } cxa;')
	// the empty tree (`[]`, cx-private#1963) is one leaf per unit, never an
	// arena header per leaf (cx-private#1934 lever 9: a tree of depth d has
	// 2^d of them); nothing the generated C emits writes into a literal
	s.writeln('static cxa cxn_empty_tree = { 0, 0 };')
	s.writeln('typedef struct { int64_t n; const uint8_t* p; } cxs;')
	s.writeln('typedef struct { volatile int* sig; double (*pow_)(double, double); double (*sqrt_)(double); void* (*alloc)(void*, int64_t); void* arena; void (*mark)(void*, int64_t*); void (*release)(void*, const int64_t*); void* (*fmtf)(void*, double); int (*hcall)(void*, int64_t, const uint64_t*, int64_t, uint64_t*); void* hctx; int (*par)(const void*, int64_t, int (*)(const void*, void*, int64_t, int64_t), void*); void* (*parw)(void*, int64_t); void* (*asy)(const void*, int (*)(const void*, void*, int64_t, int64_t), const void*, int64_t, int); int (*asyw)(const void*, void*, uint64_t*); int* depth; } cxn_ctx;')
	// the checked int arithmetic and the square root: the compiler's builtins
	// under cc; under tcc (cx-private#2050: the run-time tier compiles with
	// V's tcc, which has no __builtin_*_overflow, no __int128 and no
	// _Thread_local) the same checks written out, exact on every operand
	// (the products and sums are computed on the unsigned two's complement,
	// so no signed overflow happens on the way), and libm's sqrt, which is
	// correctly rounded as the builtin's instruction is
	s.writeln('#ifdef __TINYC__')
	s.writeln('static inline int cxn_add_ovf(int64_t a, int64_t b, int64_t* r) { if ((b > 0 && a > INT64_MAX - b) || (b < 0 && a < INT64_MIN - b)) return 1; *r = (int64_t)((uint64_t)a + (uint64_t)b); return 0; }')
	s.writeln('static inline int cxn_sub_ovf(int64_t a, int64_t b, int64_t* r) { if ((b < 0 && a > INT64_MAX + b) || (b > 0 && a < INT64_MIN + b)) return 1; *r = (int64_t)((uint64_t)a - (uint64_t)b); return 0; }')
	s.writeln('static inline int cxn_mul_ovf(int64_t a, int64_t b, int64_t* r) { if (a == 0 || b == 0) { *r = 0; return 0; } if ((a == -1 && b == INT64_MIN) || (b == -1 && a == INT64_MIN)) return 1; int64_t p = (int64_t)((uint64_t)a * (uint64_t)b); if (p / b != a) return 1; *r = p; return 0; }')
	s.writeln('#define cxn_sqrt(x) sqrt(x)')
	s.writeln('#else')
	s.writeln('#define cxn_add_ovf(a, b, r) __builtin_add_overflow(a, b, r)')
	s.writeln('#define cxn_sub_ovf(a, b, r) __builtin_sub_overflow(a, b, r)')
	s.writeln('#define cxn_mul_ovf(a, b, r) __builtin_mul_overflow(a, b, r)')
	s.writeln('#define cxn_sqrt(x) __builtin_sqrt(x)')
	s.writeln('#endif')
	// RULING SUM-270 (a) (sum_blocks.v): a float sink's block end, a call of its own (cold, never
	// inlined; tcc ignores both attributes) — nsink_f64_add
	s.writeln('__attribute__((noinline, cold)) static double cxn_blk_flush(double* t, double f) { *t += f; return 0.0; }')
	s.writeln('static inline double cxn_f(uint64_t u) { double d; memcpy(&d, &u, 8); return d; }')
	s.writeln('static inline uint64_t cxn_u(double d) { uint64_t u; memcpy(&u, &d, 8); return u; }')
	// the arena's bump pointer and room (NArena's first two fields): an
	// allocation that fits is three stores here; past the chunk, native_arena_alloc
	s.writeln('typedef struct { uint8_t* cur; int64_t left; int64_t step; int64_t gives; } cxn_bump;')
	// cxn_asc: how many bytes at the start of p[0..m) are ASCII — m when all
	// are, else a position at or before the first byte that is not, every byte
	// before it ASCII. 64 bytes a step with no leave inside a step (the words of
	// a step are or-ed, a loop cc -O2 makes wide), then a word, then a byte a
	// step. str-length and str-slice read through it (cx-private#2052,
	// reverse-complement: a 1 MiB chunk's length a byte a step and its slice's
	// ASCII test a word a step were ~27 % of the program's user time)
	s.writeln('static inline int64_t cxn_asc(const uint8_t* p, int64_t m) { int64_t k = 0; uint64_t w; int j; for (; k + 64 <= m; k += 64) { uint64_t a = 0; for (j = 0; j < 64; j += 8) { memcpy(&w, p + k + j, 8); a |= w; } if (a & 0x8080808080808080ULL) return k; } for (; k + 8 <= m; k += 8) { memcpy(&w, p + k, 8); if (w & 0x8080808080808080ULL) return k; } for (; k < m; k++) if (p[k] & 0x80) return k; return m; }')
	s.writeln('static inline void* cxn_alloc(const cxn_ctx* c, int64_t n) { int64_t sz = (n + 15) & ~(int64_t)15; cxn_bump* b = (cxn_bump*)c->arena; if (sz <= b->left) { void* p = b->cur; b->cur += sz; b->left -= sz; return p; } return c->alloc(c->arena, n); }')
	s.writeln('static inline cxa* cxn_arr(const cxn_ctx* c, int64_t cap) { cxa* a = (cxa*)cxn_alloc(c, 16); if (!a) return 0; a->n = 0; a->d = cap > 0 ? (uint64_t*)cxn_alloc(c, 8 * cap) : 0; if (cap > 0 && !a->d) return 0; a->d = a->d; return a; }')
	// a push is a store; its growth is a function of its own (cx-private#2052,
	// n-body: in a large unit cc -O2 kept the whole push out of line, a call per
	// yielded element). tcc ignores both attributes and compiles the same C
	s.writeln('static __attribute__((noinline)) int cxn_push_grow(const cxn_ctx* c, cxa* a, int64_t* cap, uint64_t v) { int64_t nc = *cap ? *cap * 2 : 8; uint64_t* nd = (uint64_t*)cxn_alloc(c, 8 * nc); if (!nd) return 1; if (a->n) memcpy(nd, a->d, 8 * a->n); a->d = nd; *cap = nc; a->d[a->n++] = v; return 0; }')
	s.writeln('static inline __attribute__((always_inline)) int cxn_push(const cxn_ctx* c, cxa* a, int64_t* cap, uint64_t v) { if (__builtin_expect(a->n == *cap, 0)) return cxn_push_grow(c, a, cap, v); a->d[a->n++] = v; return 0; }')
	// a self call's depth: past it the call answers BAIL and the compiled
	// tree (with the #319 stack guard) runs the def. It is the run's own
	// counter (NativeCtx.depth, an int in the calling frame), not a
	// thread-local: tcc has none on macOS (cx-private#2050), and a run's
	// self calls all carry its ctx
	s.writeln('#define cxn_depth (*ctx->depth)')
}

// str_lit is a string literal: its bytes at file scope, read as a cxs
fn (mut g NGen) str_lit(v string) (string, &NTy) {
	g.fid++
	id := g.fid
	mut bytes := []string{cap: v.len + 1}
	for i in 0 .. v.len {
		bytes << '${v[i]}'
	}
	bytes << '0'
	g.sdecl << 'static const uint8_t cxl${id}[] = {${bytes.join(',')}};'
	g.sdecl << 'static const cxs cxls${id} = {${v.len}, cxl${id}};'
	return '((cxs*)&cxls${id})', nty(.str)
}

fn native_lit(v cx.Node) ?(string, &NTy) {
	if !v.is_scalar_node() {
		return none
	}
	sn := v.scalar_node()
	if sn.data_type == cx.ScalarType.int_type && sn.value.is_int() {
		x := sn.value.int_value()
		if x == eval_i64_min {
			return '(-9223372036854775807LL - 1)', nty(.i64_)
		}
		return '((int64_t)${x}LL)', nty(.i64_)
	}
	if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
		return 'cxn_f(0x${math.f64_bits(sn.value.float_value()):016x}ULL)', nty(.f64_)
	}
	if sn.data_type == cx.ScalarType.bool_type && sn.value.is_bool() {
		if sn.value.bool_value() {
			return '1', nty(.bool_)
		}
		return '0', nty(.bool_)
	}
	return none
}

// widen reads an int or float operand as the float lane's f64.
// nsink_f64_add is the C of a float yield's add into a sink (RULING SUM-270 (a), sum_blocks.v):
// accf the block's sum from 0.0, acct the finished blocks' sums in order, accn the yields so far.
// The block's end is cxn_blk_flush, a call: written in the loop (acct += accf; accf = 0), cc -O2
// made it a select on the add chain and stopped vectorizing the loop (spectral-norm native 53 ->
// 64 ms in core-seat44's ten-time of sb-r44 4ddbe0f04; native_sum_flush_test).
fn nsink_f64_add(accf string, acct string, accn string, yv string) string {
	return '  if (__builtin_expect(${accn} != 0 && (${accn} & ${sum_block_rows - 1}) == 0, 0)) ${accf} = cxn_blk_flush(&${acct}, ${accf}); ${accf} += ${yv}; ${accn}++;'
}

// nsink_strip_head / nsink_f64_add_bare / nsink_strip_tail: a summing round over one generator
// that yields at most once a step is written strip-mined (sum-blocks-r6): an outer loop over the
// blocks, an inner loop to the block's edge (at most the block's yields left, so the inner loop
// never crosses an edge) whose add is the bare one, the block's end between the inner loops — read
// once a block, not at each yield. r5's test before each add (nsink_f64_add) read spectral-norm native
// 36 ms against main's 31 (box-p-pc270sg); a C copy of its row loop strip-mined runs at main's. The
// same blocks (a block ends only when a yield follows it: the flush when the edge is reached with
// steps left, which adds +0.0 to the total at worst), the same answer (native_sum_flush_test).
fn nsink_strip_head(ii string, n string, lim string, accn string) string {
	return '  for (${ii} = 0; ${ii} < ${n}; ) { /* cxn sum blocks */ ${lim} = ${ii} + ${sum_block_rows} - (${accn} & ${sum_block_rows - 1}); if (${lim} > ${n}) ${lim} = ${n};\n  for (; ${ii} < ${lim}; ${ii}++) {'
}

fn nsink_f64_add_bare(accf string, accn string, yv string) string {
	return '  ${accf} += ${yv}; ${accn}++;'
}

fn nsink_strip_tail(ii string, n string, accf string, acct string, accn string) string {
	return '  if (${ii} < ${n} && ${accn} != 0 && (${accn} & ${sum_block_rows - 1}) == 0) ${accf} = cxn_blk_flush(&${acct}, ${accf}); }'
}

fn widen(e string, t &NTy) string {
	return if t.k == .i64_ { '((double)${e})' } else { e }
}

// pointer-shaped slot variables are declared void*; reads cast to the shape
fn (mut g NGen) read_slot(s int, ty &NTy) string {
	v := g.sv(s, ty)
	if ty.ptr() {
		return '((${ctype(ty)})${v})'
	}
	return v
}

fn (mut g NGen) write_slot(s int, ty &NTy, e string) {
	g.b.writeln('  ${g.sv(s, ty)} = ${e};')
	g.set_sty(s, ty)
}

// native_loop_hb_on: the host-bound rule reads each loop on its own as well
// as the whole def (NGen.loop_hb, https://github.com/cx-home/cx-core-code/issues/473
// S2); CX_NATIVE_LOOP_HOSTBOUND=0 is the off arm (the whole-def rule alone)
const native_loop_hb_on = os.getenv('CX_NATIVE_LOOP_HOSTBOUND') != '0'

// loop_hb: loop node N's body generated with OPS native operations (kept:
// NGen.kops; a comprehension's generator sources are not its body) and the
// host sites from index H0 on. CALLS are the body's calls of defs the native
// tier refused (native_hb_refused_call: a def's call through the evaluator),
// and, where the compiled tree runs the loop or a part of its body whole at a
// 'cn' site, the refused defs' calls that node makes (cn_refused_calls). When
// CALLS is at least one and at least OPS, every turn is the compiled tree's
// work or a call of a def that runs compiled anyway, and the unit only pays
// the conversion of its arguments around it: the unit is host-bound
// (NGen.lhb, read by native_gen_q). The whole-def count passes such a unit —
// the connector's s--page-idvs and s--page-vstates (`ops 19 hosts 3` / `ops
// 19 hosts 9`), whose [?to-sequence [?for …]] is ONE 'cn' site (`loop to_seq
// ops 0 host-run def calls 2 hosts 1`): 59,577 values converted on row 75 for
// loops the compiled tree ran (https://github.com/cx-home/cx-core-code/issues/473
// S2). A builtin site does not count: a loop of arithmetic with a host call
// a turn still generates. A callee not refused yet (state 0, or building)
// does not count either: the caller generates, and its unit stays.
// CX_NATIVE_TRACE prints a 'cx-native: loop' line per loop with the counts.
fn (mut g NGen) loop_hb(n &CN, h0 int, ops int) {
	mut calls := 0
	for i in h0 .. g.hosts.len {
		h := g.hosts[i]
		if native_hb_refused_call(h) {
			calls++
		} else if h.kind == 'cn' && !isnil(h.cn) && !isnil(g.ds) {
			// the loop (or a part of its body) run whole by the compiled tree
			// at a 'cn' site: the calls of refused defs it makes are the
			// loop's, around no native operation of its own — the
			// connector's s--page-idvs and s--page-vstates are exactly this:
			// `loop to_seq ops 0 … hosts 1`, the unit converting the page's
			// records and items for a loop the compiled tree runs anyway
			mut budget := 4096
			calls += cn_refused_calls(h.cn, g.ds, mut budget)
		}
	}
	if native_trace {
		native_tr('cx-native: loop ${n.k} ops ${ops} host-run def calls ${calls} hosts ${g.hosts.len - h0}')
	}
	if calls > 0 && calls >= ops {
		g.lhb = 'a loop (${n.k}) of ${calls} calls to refused defs, ${ops} native operations'
	}
}

// loop_src_enter: comprehension N's generator sources become the innermost
// (NGen.lsrc) — each step's expression and its kids; answers the outer
// base and source count, which gen sets back after N
@[noinline]
fn (mut g NGen) loop_src_enter(n &CN) (int, int) {
	ob, oops := g.lsb, g.lsops
	g.lsb = g.lsrc.len
	g.lsops = 0
	for st in n.fr.steps {
		if st.kind == .gen && !isnil(st.expr) {
			g.lsrc << voidptr(st.expr)
			for kd in st.expr.kids {
				if !isnil(kd) {
					g.lsrc << voidptr(kd)
				}
			}
		}
	}
	return ob, oops
}

@[noinline]
fn (g &NGen) is_loop_src(n &CN) bool {
	for i in g.lsb .. g.lsrc.len {
		if g.lsrc[i] == voidptr(n) {
			return true
		}
	}
	return false
}

// cn_refused_calls: the [$def …] calls in compiled-tree node N's subtree
// whose def (by name in scope DS) the native tier refused for good, walking
// at most BUDGET nodes
fn cn_refused_calls(n &CN, ds &Scope, mut budget &int) int {
	if isnil(n) || budget <= 0 {
		return 0
	}
	budget--
	mut c := 0
	if n.k == .call_d && n.name != '' {
		clp := scope_closure_ptr(ds, n.name)
		if !isnil(clp) {
			cd := clp.compiled()
			if !isnil(cd) && native_declined(cd) {
				c++
			}
		}
	}
	for kd in n.kids {
		c += cn_refused_calls(kd, ds, mut budget)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			c += cn_refused_calls(st.expr, ds, mut budget)
		}
		c += cn_refused_calls(n.fr.yield, ds, mut budget)
	}
	return c
}

// native_hb_refused_call: host site H is a def's call through the evaluator
// (no builtin, operator or site kind) whose def the native tier refused for
// good (state 3: host-bound, the cache's mark, or outside the subset)
fn native_hb_refused_call(h NHost) bool {
	if h.kind != '' || h.bname != '' || h.op != '' || h.name == '' || isnil(h.ds) {
		return false
	}
	clp := scope_closure_ptr(h.ds, h.name)
	if isnil(clp) {
		return false
	}
	cd := clp.compiled()
	return !isnil(cd) && native_declined(cd)
}

// gen generates node N (gen_node), counting the loop nodes around it (lpn)
fn (mut g NGen) gen(n &CN) (string, &NTy) {
	if g.presub.len > 0 && !isnil(n) {
		if pv := g.presub[voidptr(n)] {
			return pv, nty(.i64_)
		}
	}
	lp := !isnil(n) && (!isnil(n.fr) || n.k in [.for_, .loop_, .reduce, .iter_, .scan_seq, .to_seq])
	k0 := g.kops
	if lp {
		g.lpn++
	}
	// a comprehension's body is its steps and yield less its generator
	// sources (NGen.lsrc): their operations run once, not a turn
	fr := lp && native_loop_hb_on && !isnil(n.fr)
	src := !fr && g.insrc == 0 && g.lsrc.len > g.lsb && !isnil(n) && g.is_loop_src(n)
	mut ob, mut oops := 0, 0
	if fr {
		ob, oops = g.loop_src_enter(n)
	}
	if src {
		g.insrc++
	}
	scur := g.cur
	g.cur = voidptr(n)
	h0 := g.hosts.len
	e, t := g.gen_node(n)
	g.cur = scur
	if lp && g.ok && g.lhb == '' && native_loop_hb_on {
		// the loop's own operations and calls, before its node is counted
		g.loop_hb(n, h0, g.kops - k0 - if fr { g.lsops } else { 0 })
	}
	if fr {
		g.lsrc.trim(g.lsb)
		g.lsb, g.lsops = ob, oops
	}
	if !isnil(n) && (n.k in [.op, .logic, .for_, .reduce, .loop_, .scan_seq, .path, .cast, .match_]
		|| (n.k == .call_b && g.hosts.len == h0)) && !(native_dispatch_rule_on && cn_is_str_test(n)) {
		g.nops++
		g.kops++
	}
	if src {
		g.insrc--
		g.lsops += g.kops - k0
	}
	if lp {
		g.lpn--
	}
	if g.ok && g.inpl_calls.len > 0 && !isnil(n) {
		if f := g.inpl_calls[voidptr(n)] {
			if !lip_safe_answer(t) {
				// the answer may hold the loop's array: the next join is
				// the join as before (loop_inplace, cx-private#2120 S1)
				g.b.writeln('  ${f} = 0;')
			}
		}
	}
	if !g.ok && g.why == '' {
		g.why = if isnil(n) { 'nil' } else { '${n.k} ${n.name}' }
	}
	return e, t
}

fn (mut g NGen) gen_node(n &CN) (string, &NTy) {
	if !g.ok || isnil(n) {
		return g.fail()
	}
	if n.k == .to_seq && n.kids.len == 1 && n.kids[0].k == .iter_ && n.kids[0].name == 'zip' {
		// [?to-sequence [?zip …]] over native collections (census item L,
		// fasta's cumulative): its tuples built in place
		sz := g.snap()
		zv, zt := g.gen_zip_seq(n)
		if g.ok {
			return zv, zt
		}
		g.undo(sz)
	}
	if n.k == .iter_ && n.name == 'call_l' && g.lams.len > 0 && n.kids.len >= 1 && n.kids[0].k == .local {
		// a call of a parameter that holds a [?fn] literal (census item J)
		if lam := g.lams[n.kids[0].slot + g.soff] {
			return g.gen_lam_call(n, lam)
		}
	}
	match n.k {
		.elem_ {
			// the impure tree's [?element] arm (https://github.com/cx-home/cx-core-code/issues/413
			// P5) is made only when native code takes no impure def: the tree's
			g.why = 'elem_: the impure tree\'s [?element] arm'
			return g.fail()
		}
		.call_e {
			// an impure native's call (cx-private#2047): an 'eff' host site
			return g.gen_eff_call(n)
		}
		.lit {
			if n.v.is_scalar_node() && n.v.scalar_node().data_type == cx.ScalarType.string_type
				&& n.v.scalar_node().value.is_string() {
				return g.str_lit(n.v.scalar_node().value.string_value())
			}
			// cx-examples#249: the compiled tree's `[]` is the shared compact empty array
			if (n.v.is_array_node() && n.v.array_items().len == 0)
				|| (n.v.is_element() && n.v.element_head().name == arr_marker_name
				&& n.v.element().items.len == 0 && n.v.element().attrs.len == 0) {
				// `[]`: the empty tree (cx-private#1963, binary-trees' leaf) —
				// an array with no items is a tree of any depth; one static
				// leaf, not an arena header per leaf (lever 9)
				r := g.t(nty(.tree))
				g.b.writeln('  ${r} = &cxn_empty_tree;')
				return r, nty(.tree)
			}
			e, t := native_lit(n.v) or {
				// cx-private#1975: a literal outside the native kinds (null,
				// a keyword …) is an opaque constant, handed in by ctx->hcall
				if n.v.is_element() && is_err_value(n.v) {
					return g.fail()
				}
				cv, ct := g.gen_host_vals([]string{}, []&NTy{}, NHost{
					kind:  'const'
					knode: n.v
					rt:    nty(.opq)
				})
				if g.ok && n.v.is_scalar_node() && n.v.scalar_node().data_type == cx.ScalarType.atom_type
					&& n.v.scalar_node().value.is_string() {
					// a keyword literal: its text known here (NTy.atom)
					return cv, &NTy{
						k:    .opq
						atom: n.v.scalar_node().value.string_value()
					}
				}
				return cv, ct
			}
			return e, t
		}
		.local {
			if g.srecs.len > 0 && (n.slot + g.soff) in g.srecs {
				// a fold's accumulator kept in C variables is read by member
				// only (gen_fold_srec): any other read leaves the fold plain
				g.why = 'a whole read of a fold accumulator kept in C variables'
				return g.fail()
			}
			if lit := g.plit[n.slot] {
				// an inlined call's parameter bound to a literal (cx-private#2051)
				return g.gen(lit)
			}
			if iv := g.lint[n.slot + g.soff] {
				// read once in the int shape before the loop (loop_hoist_ints)
				return iv, nty(.i64_)
			}
			t := g.sty(n.slot) or { return g.fail() }
			if g.owned.len > 0 && (n.slot + g.soff) in g.owned {
				g.own_reads++
				if voidptr(n) in g.own_acc {
					g.own_ok++
				}
			}
			return g.read_slot(n.slot, t), t
		}
		.free {
			return g.gen_free(n.name)
		}
		.path {
			if n.c.kinds.len == 1 && n.c.kinds[0] == 'gcol' {
				if !isnil(g.gcol) && n.kids.len == 1 && n.kids[0].k == .local
					&& n.kids[0].slot == g.gcol.gs && n.steps.len == 1 {
					ci := g.gcol.names.index(n.steps[0].name)
					if ci >= 0 {
						// the binder's values over the group's members, in
						// frame order — a native sequence (gen_for_group_bind's
						// column, cx-core-code#273)
						ct := &NTy{
							k:    .arr
							elem: g.gcol.tys[ci]
						}
						r := g.t(ct)
						g.b.writeln('  ${r} = ${g.gcol.cols[ci]}[${g.gcol.gi}];')
						return r, ct
					}
				}
				// any other $group column read is the compiled tree's
				// (exec_group_column, cx-private#1934 census item C)
				g.why = 'a \$group column read'
				return g.fail()
			}
			if g.srecs.len > 0 && n.kids.len == 1 && n.kids[0].k == .local {
				if sr := g.srecs[n.kids[0].slot + g.soff] {
					// a member of a fold's accumulator kept in C variables
					// (gen_fold_srec): the field's variable
					if n.steps.len != 1 || n.steps[0].kind != .member || n.steps[0].name_kind != '' {
						return g.fail()
					}
					fi := sr.ty.keys.index(n.steps[0].name)
					if fi < 0 {
						return g.fail()
					}
					mut srm := unsafe { sr }
					srm.reads[fi]++
					return sr.vars[fi], sr.ty.fts[fi]
				}
			}
			mut e, mut t := g.gen(n.kids[0])
			if !g.ok {
				return g.fail()
			}
			if t.k == .opq && t.osrc == 'csvrow' && n.steps.len == 1 && n.steps[0].kind == .member
				&& n.steps[0].name_kind == '' && n.steps[0].computed_name == '' {
				// a member of a csv row (NTy.osrc 'csvrow', cx-core-code#270):
				// the cell, a string — apply_value_path's read, answered as a
				// native string (a column the row lacks bails: the walker's
				// absence is no string)
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${e};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'path'
					tys:   [t]
					rt:    nty(.str)
					steps: n.steps
				})
			}
			if t.k == .opq || (t.k == .arr && n.steps.len > 0) {
				// a step of an opaque value (cx-private#1976): the compiled
				// tree's apply_value_path through ctx->hcall, its answer opaque.
				// A member step of a native collection too — the walker's step
				// of a `(…)` literal (cx-private#2047: the H2O join's
				// [= $ans ({v1: …, n: …})] read as $ans.v1), which native
				// code refused ('path ans')
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${e};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'path'
					tys:   [t]
					rt:    nty(.opq)
					steps: n.steps
				})
			}
			for stp in n.steps {
				// a record's member read only: an attribute or child step
				// (cx-private#1974) stays the compiled tree's
				if t.k != .rec || stp.name_kind != '' || stp.kind != .member {
					return g.fail()
				}
				idx := t.keys.index(stp.name)
				if idx < 0 {
					return g.fail()
				}
				ft := t.fts[idx]
				// an opaque field reads as its index into this call's opaque
				// list, as an opaque argument does (cx-private#1976)
				e = dec('(${e})[${idx}]', ft)
				t = ft
			}
			return e, t
		}
		.map_ {
			if g.srecs.len > 0 {
				for _, sr in g.srecs {
					if sr.tail == voidptr(n) {
						// the answer of a fold's step whose accumulator is
						// kept in C variables: the fields assigned in place
						mut srm := unsafe { sr }
						return g.gen_srec_tail(n, mut srm)
					}
				}
			}
			mut fts := []&NTy{}
			mut vals := []string{}
			for i, kid in n.kids {
				if n.c.kinds[i] != 'string' {
					return g.fail()
				}
				// a record built by a fold's step outside any held place (fstep)
				// is the accumulator the next step reads, not an item the walker
				// keeps: its values are not held, an err there ends the run as
				// the step's would (errors case (ii); fasta's write, the record
				// {acc: [$io:write-string …], seed: …})
				v, t := if g.fstep > 0 && g.hold == 0 { g.gen(kid) } else { g.gen_held(kid) }
				if !g.ok || t.k == .never || !native_no_errv_held([t]) {
					return g.fail()
				}
				// read every value before the record is allocated
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				fts << t
				vals << enc(tv, t)
			}
			rt := &NTy{
				k:    .rec
				keys: n.c.keys.clone()
				fts:  fts
			}
			p := g.t(rt)
			g.b.writeln('  ${p} = (uint64_t*)cxn_alloc(ctx, ${8 * vals.len}); if (!${p}) return 1;')
			for i, v in vals {
				g.b.writeln('  ${p}[${i}] = ${v};')
			}
			return p, rt
		}
		.op {
			return g.gen_op(n)
		}
		.seq, .arr {
			// a `(…)` / `[…]` literal of native values of one shape (a
			// native value is never absent, so every item contributes); a
			// [?splice] item adopts its value's members (gen_spliced,
			// cx-private#2046 item G)
			if n.c.kinds.len > 0 {
				return g.gen_spliced(n)
			}
			mut vals := []string{}
			mut tvs := []string{}
			mut tys := []&NTy{}
			mut et := nty(.never)
			mut mixed := false
			for kid in n.kids {
				g.hold++
				shn := g.hnode
				g.hnode = voidptr(kid)
				v, t := if n.k == .seq { g.gen_seq_item(kid) } else { g.gen(kid) }
				g.hnode = shn
				g.hold--
				if !g.ok || t.k == .never {
					return g.fail()
				}
				if et.k != .never && !ty_eq(et, t) {
					mixed = true
				}
				if (n.k == .seq && ((t.k == .arr && !t.array) || t.k == .tup)) || t.k == .opq {
					// a sequence item of a sequence keeps its rank on the
					// walker, an opaque item is no array slot: built by the
					// evaluator below
					mixed = true
				}
				et = t
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				vals << enc(tv, t)
				tvs << tv
				tys << t
			}
			if mixed || et.k == .never {
				// cx-private#1975: items of mixed shapes (or none) — the
				// sequence the compiled tree builds, made by ctx->hcall from
				// the items' values, opaque here
				if n.k == .seq && n.c.asts.len != n.kids.len {
					return g.fail()
				}
				return g.gen_host_vals(tvs, tys, NHost{
					kind: if n.k == .seq { 'seq' } else { 'arr' }
					tys:  tys
					rt:   nty(.opq)
					kast: n.c.asts
				})
			}
			// an array literal of trees is a tree (`[[$tree $d], [$tree $d]]`)
			at := if n.k == .arr && et.k == .tree {
				nty(.tree)
			} else {
				&NTy{
					k:     .arr
					elem:  et
					array: n.k == .arr
					mark:  if n.k == .arr { arr_marker_name } else { seq_marker_name }
				}
			}
			r := g.t(at)
			g.b.writeln('  ${r} = cxn_arr(ctx, ${vals.len}); if (!${r}) return 1;')
			for i, v in vals {
				g.b.writeln('  ${r}->d[${i}] = ${v};')
			}
			g.b.writeln('  ${r}->n = ${vals.len};')
			return r, at
		}
		.if_ {
			c0, tc := g.gen(n.kids[0])
			if !g.ok || tc.k != .bool_ {
				return g.fail()
			}
			if tc.bconst != 0 {
				// a condition known here (NTy.bconst, cx-private#2047): the
				// taken branch only, as the walker takes it
				return g.gen(n.kids[if tc.bconst == 2 { 1 } else { 2 }])
			}
			c := g.t(nty(.bool_))
			g.b.writeln('  ${c} = ${c0};')
			saved := g.st.clone()
			g.b.writeln('  if (${c}) {')
			a, ta := g.gen(n.kids[1])
			mut holder_then := ''
			if g.ok && ta.k != .never {
				holder_then = g.t(ta)
				g.b.writeln('  ${holder_then} = ${a};')
			}
			g.st = saved.clone()
			g.b.writeln('  } else {')
			b, tb := g.gen(n.kids[2])
			mut holder_else := ''
			if g.ok && tb.k != .never {
				holder_else = g.t(tb)
				g.b.writeln('  ${holder_else} = ${b};')
			}
			g.b.writeln('  }')
			g.st = saved.clone()
			if !g.ok {
				return g.fail()
			}
			if ta.k != .never && tb.k != .never && !ty_eq(ta, tb) {
				// an int beside an opaque number (cx-private#2046 item I:
				// pi-digits' [?if … [then -1] [else [$idiv …]]]): the int
				// travels opaque too, still an int ('id' host site)
				if ta.k == .i64_ && tb.k == .opq && tb.num {
					g.b.writeln('  if (${c}) {')
					bv, _ := g.gen_host_vals([holder_then], [ta], NHost{
						kind: 'id'
						tys:  [ta]
						rt:   tb
					})
					if !g.ok {
						return g.fail()
					}
					g.b.writeln('  ${holder_else} = ${bv}; }')
					return holder_else, tb
				}
				if tb.k == .i64_ && ta.k == .opq && ta.num {
					h2 := g.t(ta)
					g.b.writeln('  if (${c}) { ${h2} = ${holder_then}; } else {')
					bv, _ := g.gen_host_vals([holder_else], [tb], NHost{
						kind: 'id'
						tys:  [tb]
						rt:   ta
					})
					if !g.ok {
						return g.fail()
					}
					g.b.writeln('  ${h2} = ${bv}; }')
					return h2, ta
				}
				// a scalar or a string beside an opaque value that is no err
				// (the cx pivots queries' cb-cell: [then $v] for a float cell,
				// a cast's float in the other arms — cx-private#2047): the
				// native value travels opaque too ('id' host site), never
				// leaving the run
				if ta.k in [.i64_, .f64_, .bool_, .str] && tb.k == .opq && !tb.errv && !tb.merr
					&& !tb.num {
					g.b.writeln('  if (${c}) {')
					bv, _ := g.gen_host_vals([holder_then], [ta], NHost{
						kind: 'id'
						tys:  [ta]
						rt:   nty(.opq)
					})
					if !g.ok {
						return g.fail()
					}
					g.b.writeln('  ${holder_else} = ${bv}; }')
					return holder_else, nty(.opq)
				}
				if tb.k in [.i64_, .f64_, .bool_, .str] && ta.k == .opq && !ta.errv && !ta.merr
					&& !ta.num {
					h2 := g.t(ta)
					g.b.writeln('  if (${c}) { ${h2} = ${holder_then}; } else {')
					bv, _ := g.gen_host_vals([holder_else], [tb], NHost{
						kind: 'id'
						tys:  [tb]
						rt:   nty(.opq)
					})
					if !g.ok {
						return g.fail()
					}
					g.b.writeln('  ${h2} = ${bv}; }')
					return h2, nty(.opq)
				}
				// two answers of unequal shapes, one of them a record, each a
				// record, a scalar, a string or an opaque value, none an err or
				// an opaque number (native_if_opq_side): both travel opaque — each native one
				// through an 'id' host site in its branch, the node the
				// walker's own [?if] answers there. A def whose branches call
				// one def with a native value in one and an opaque one in the
				// other answered two record shapes here and was refused whole
				// (cx-core-code#268: reverse-complement's letters/4 —
				// [$lines $out 0 $text ''] beside [$lines $out $r.rem $text
				// $r.pending], pending a string in one record and opaque in the
				// other — ran on the compiled tree, 650 KB of a built
				// program's idle memory)
				if (ta.k == .rec || tb.k == .rec) && native_if_opq_side(ta) && native_if_opq_side(tb) {
					h2 := g.t(nty(.opq))
					g.b.writeln('  if (${c}) {')
					if ta.k == .opq {
						g.b.writeln('  ${h2} = ${holder_then};')
					} else {
						av, _ := g.gen_host_vals([holder_then], [ta], NHost{
							kind: 'id'
							tys:  [ta]
							rt:   nty(.opq)
						})
						if !g.ok {
							return g.fail()
						}
						g.b.writeln('  ${h2} = ${av};')
					}
					g.b.writeln('  } else {')
					if tb.k == .opq {
						g.b.writeln('  ${h2} = ${holder_else};')
					} else {
						bv, _ := g.gen_host_vals([holder_else], [tb], NHost{
							kind: 'id'
							tys:  [tb]
							rt:   nty(.opq)
						})
						if !g.ok {
							return g.fail()
						}
						g.b.writeln('  ${h2} = ${bv};')
					}
					g.b.writeln('  }')
					return h2, nty(.opq)
				}
				return g.fail()
			}
			if ta.k == .never && tb.k == .never {
				return '0', nty(.never)
			}
			if ta.k == .never {
				return holder_else, tb
			}
			if tb.k == .never {
				return holder_then, ta
			}
			// one variable for both: the else holder takes the then value
			g.b.writeln('  if (${c}) { ${holder_else} = ${holder_then}; }')
			return holder_else, ta
		}
		.let_ {
			if g.let_inlines_fn(n) {
				// cx-private#2051: a [?fn] value bound here and only ever
				// called is inlined at its calls; a let whose rest leaves the
				// subset that way is generated again with the value hosted
				sp := g.snap()
				fnv0 := g.fnv.clone()
				plit0 := g.plit.clone()
				r, rt := g.gen_let(n, true)
				if g.ok {
					return r, rt
				}
				g.undo(sp)
				g.fnv = fnv0.clone()
				g.plit = plit0.clone()
			}
			return g.gen_let(n, false)
		}
		.loop_ {
			key := '${u64(voidptr(n))}'
			nhint := g.lhint.len
			sink0 := g.sink
			sunk0 := g.sunk
			sn := g.snap()
			mut types := []&NTy{}
			mut empty := []bool{}
			for i, s in n.slots {
				mt := cn_empty_arr_lit(n.kids[i])
				empty << mt
				if mt {
					if h := g.lhint['${key}:${i}'] {
						// `[]` as an empty array of the shape the loop's
						// [continue] gives this name
						tv := g.t(h)
						g.b.writeln('  ${tv} = cxn_arr(ctx, 0); if (!${tv}) return 1;')
						g.write_slot(s, h, tv)
						types << h
						continue
					}
				}
				v, t := g.gen(n.kids[i])
				if !g.ok || t.k == .never {
					return g.fail()
				}
				g.write_slot(s, t, v)
				types << t
			}
			lint0 := g.lint.clone()
			g.loop_hoist_ints(n, types)
			if !g.ok {
				g.lint = lint0.clone()
				return g.fail()
			}
			// a loop name holding a number of its own (cx-private#2052): one
			// copy at the entry, so the caller's value is never written; its
			// reads are then counted in the body (gen_own_name)
			on0 := g.own_names.clone()
			for i, s in n.slots {
				if types[i].k == .opq && types[i].num && !types[i].errv && !types[i].merr
					&& g.own_loop_name(n, i) {
					v0 := g.read_slot(s, types[i])
					cv := g.t(types[i])
					g.b.writeln('  ${cv} = ${v0};')
					ov, ot := g.gen_host_vals([cv, '1'], [types[i], nty(.i64_)], NHost{
						op:  '*'
						own: [false, false]
						tys: [types[i], nty(.i64_)]
						rt:  types[i]
					})
					if !g.ok || !ty_eq(ot, types[i]) {
						return g.fail()
					}
					g.write_slot(s, types[i], ov)
					g.own_names[s + g.soff] = n.kids[n.kids.len - 1]
				}
			}
			g.fid++
			k := g.fid
			mut mk := ''
			mp0 := g.b.len
			if types.all(native_ty_compact(it)) {
				mk = 'lm${k}'
				g.tdecl << '  int64_t ${mk}[5];'
				g.tdecl << '  int64_t lq${k} = 0;'
				// lq: the step garbage this loop lets gather (the arena's step)
				g.b.writeln('  ctx->mark(ctx->arena, ${mk}); lq${k} = ((cxn_bump*)ctx->arena)->step;')
				if types.any(ty_has_opq(it)) {
					// a loop name carries an opaque value a round may make: the
					// release at [continue] keeps the opaque list (cx-private#2047)
					g.b.writeln('  ${mk}[4] = -1;')
				}
			}
			mp1 := g.b.len
			g.lcr.delete(k)
			mut ob := ''
			// ... and a loop whose names hold no opaque value packs too when its round makes an
			// effect call (https://github.com/cx-home/cx-private/issues/2052): an effect's answer is
			// opaque, and reverse-complement's chunk loop (its names a count and a string) kept
			// every round's 1 MiB bytes chunk to the def's end — 254 MB read peaked 497 MB
			if types.all(it.k == .opq || !ty_has_opq(it))
				&& (types.any(it.k == .opq) || g.cn_has_eff(n)) {
				ob, _ = g.gen_host_vals([], [], NHost{
					kind: 'olen'
					rt:   nty(.i64_)
				})
				if !g.ok {
					return g.fail()
				}
			}
			// the loop's own state (cx-private#2051): a name whose value every
			// round is the round's own fresh value and that the body reads
			// once a round is the loop's own after its first round — a fold
			// whose init it is copies it before the first round only
			// (reduce_fold); the flag turns at every [continue]
			lo0 := g.loop_owned.clone()
			mut lflags := []string{}
			for i, s in n.slots {
				mut f := ''
				if types[i].k == .arr && types[i].array && g.loop_fresh(n, i)
					&& g.loop_reads_once(n, s) {
					f = 'lo${k}_${i}'
					g.tdecl << '  int ${f} = 0;'
					g.b.writeln('  ${f} = 0;')
					g.loop_owned[s + g.soff] = f
				}
				lflags << f
			}
			// a name the loop rearranges where it lies (cx-private#2120 S1):
			// its next value is a join of slices of itself and every other
			// read of it in the round is done before the join
			// (loop_inplace) — the first rearrangement makes the loop's own
			// copy (the join as before), every later one moves the items in
			// that copy
			li0 := g.loop_inpl.clone()
			ij0 := g.inpl_joins.clone()
			ic0 := g.inpl_calls.clone()
			mut iflags := []string{}
			// S6 + S7 (cx-private#2120 addendum 3): a loop of flips' shape
			// proves the item bound where it takes its buffer (lb<k>)
			mut fap := -1
			mut fcp := -1
			if native_loop_bound_on && native_loop_inplace_on {
				if fs := g.lip_flips(n, types) {
					if lflags[fs.ap] == '' {
						fap = fs.ap
						fcp = fs.cp
						g.tdecl << '  int lb${k} = 0;'
						g.b.writeln('  lb${k} = 0;')
					}
				}
			}
			for i, s in n.slots {
				mut f := ''
				if native_loop_inplace_on && lflags[i] == '' && types[i].k == .arr
					&& types[i].array {
					if lw := g.loop_inplace(n, i) {
						f = 'li${k}_${i}'
						g.tdecl << '  int ${f} = 0;'
						// a start that is a new array nothing else reads is the
						// loop's own from the first round: no copy (S1 (4))
						own := n.kids[i].k == .local
							&& (g.fresh_par[n.kids[i].slot + g.soff] or { false })
						if own && i == fap {
							// S10 part 2: the start's join written into the loop's
							// stack block (count <= 64) — the array is the loop's
							// buffer and named nowhere else
							if fj := g.fpar_fj[n.kids[i].slot + g.soff] {
								g.lip_fj_block(fj, 'ljb${k}_${i}')
							}
							// S6: one pass over the own start proves the bound
							sv := g.sv(s, types[i])
							g.b.writeln('  ${f} = 1; /* cxn loop in-place own start */')
							// S10: the start's join tested the bound as it copied
							// (jb_, its array jp_): no second pass
							if '  uint64_t jb_ = 0; int jk_ = 0; void* jp_ = 0;' in g.tdecl {
								g.b.writeln('  { cxa* s_ = (cxa*)${sv}; int64_t n_ = s_->n; if (jk_ && jp_ == (void*)s_) lb${k} = n_ >= 1 && jb_ == 0; /* cxn loop bound: own start from the join */ else { uint64_t bad_ = 0; for (int64_t q_ = 0; q_ < n_; q_++) bad_ |= (uint64_t)(s_->d[q_] >= (uint64_t)n_); lb${k} = n_ >= 1 && bad_ == 0; } jk_ = 0; } /* cxn loop bound: own start */')
							} else {
								g.b.writeln('  { cxa* s_ = (cxa*)${sv}; int64_t n_ = s_->n; uint64_t bad_ = 0; for (int64_t q_ = 0; q_ < n_; q_++) bad_ |= (uint64_t)(s_->d[q_] >= (uint64_t)n_); lb${k} = n_ >= 1 && bad_ == 0; } /* cxn loop bound: own start */')
							}
						} else if own {
							g.b.writeln('  ${f} = 1; /* cxn loop in-place own start */')
						} else if native_loop_inplace_stack && i == fap {
							// S6: the stack-start copy proves the bound; the copy
							// is taken only at the first reversal (a first item 0
							// answers the count with no copy; S7: an item 0 at
							// first + 1 answers the count + 1)
							sv := g.sv(s, types[i])
							sb := 'lsb${k}_${i}'
							cv := g.read_slot(n.slots[fcp], types[fcp])
							g.tdecl << '  uint64_t ${sb}[${native_loop_inplace_words + 2}];'
							g.b.writeln('  { cxa* s_ = (cxa*)${sv}; int64_t n_ = s_->n;')
							g.b.writeln('  if (n_ >= 1 && n_ <= ${native_loop_inplace_words}) { uint64_t a0_ = s_->d[0];')
							g.b.writeln('    if (a0_ == 0) { r${k}_i = ${cv}; goto L${k}_end; }')
							if native_loop_last_on {
								g.b.writeln('    if (a0_ < (uint64_t)n_ && s_->d[a0_] == 0) { if (cxn_add_ovf(${cv}, 1, &r${k}_i)) return 1; goto L${k}_end; } /* cxn loop last: start */')
							}
							g.b.writeln('    cxa* c_ = (cxa*)${sb}; uint64_t bad_ = 0; c_->n = n_; c_->d = ${sb} + 2; for (int64_t q_ = 0; q_ < n_; q_++) { uint64_t x_ = s_->d[q_]; c_->d[q_] = x_; bad_ |= (uint64_t)(x_ >= (uint64_t)n_); }')
							g.b.writeln('    ${sv} = c_; ${f} = 1; lb${k} = bad_ == 0; } else if (n_ <= ${native_loop_inplace_words}) { cxa* c_ = (cxa*)${sb}; c_->n = n_; c_->d = ${sb} + 2; ${sv} = c_; ${f} = 1; } else ${f} = 0; } /* cxn loop in-place stack start */ /* cxn loop bound: stack start */')
						} else if native_loop_inplace_stack {
							// the loop's own copy of a short start is a stack block
							// (cx-private#2120 S1 RULE 22:40): no arena, no mark
							sv := g.sv(s, types[i])
							sb := 'lsb${k}_${i}'
							g.tdecl << '  uint64_t ${sb}[${native_loop_inplace_words + 2}];'
							g.b.writeln('  if (((cxa*)${sv})->n <= ${native_loop_inplace_words}) { cxa* s_ = (cxa*)${sv}; cxa* c_ = (cxa*)${sb}; c_->n = s_->n; c_->d = ${sb} + 2; for (int64_t q_ = 0; q_ < c_->n; q_++) c_->d[q_] = s_->d[q_]; ${sv} = c_; ${f} = 1; } else ${f} = 0; /* cxn loop in-place stack start */')
						} else {
							g.b.writeln('  ${f} = 0;')
						}
						g.lip_mk[f] = mk
						g.loop_inpl[s + g.soff] = f
						for q in lw.joins {
							g.inpl_joins[q] = true
						}
						for q in lw.calls {
							g.inpl_calls[q] = f
						}
					}
				}
				iflags << f
			}
			if mk != '' && iflags.any(it != '') {
				g.tdecl << '  int lmk${k} = 0;'
				g.b.writeln('  lmk${k} = 0;')
			}
			// S6 for a node loop (addendum 5): a name whose [continue] value
			// rotates its first K items left by one (K a number the loop never
			// binds) proves 1 <= K <= count where it takes its buffer; the
			// turn then rotates with no guard and no overflow test
			mut rflags := []string{len: n.slots.len}
			mut rks := []string{len: n.slots.len}
			if native_loop_bound_on {
				mut rconts := []&CN{}
				cn_conts(n.kids[n.kids.len - 1], mut rconts)
				mut rbound := []int{}
				cn_slots_bound(n.kids[n.kids.len - 1], mut rbound)
				for i, s in n.slots {
					if iflags[i] == '' || i == fap || rconts.len != 1
						|| rconts[0].kids.len != n.slots.len {
						continue
					}
					mut noinl := g.inl.clone()
					noinl << g.root
					w := NLip{
						noinl: noinl
					}
					kn := w.lip_rot1(rconts[0].kids[i], s, g.ds, map[int]&CN{}, 0) or { continue }
					if kn.k != .local || kn.slot in n.slots || kn.slot in rbound {
						continue
					}
					kt := g.sty(kn.slot) or { continue }
					if kt.k != .i64_ {
						continue
					}
					sv := g.sv(s, types[i])
					rflags[i] = 'lr${k}_${i}'
					rks[i] = g.read_slot(kn.slot, kt)
					g.tdecl << '  int ${rflags[i]} = 0;'
					g.b.writeln('  ${rflags[i]} = ${iflags[i]} && ${rks[i]} >= 1 && ${rks[i]} <= ((cxa*)${sv})->n; /* cxn loop bound: rotate start */')
				}
			}
			if fap >= 0 && iflags[fap] != '' {
				// S6: the bound holds — the turn reads, tests and swaps with no
				// range test, no cut and no overflow test on first + 1; S7:
				// the exit test is read through the reversal (the old item at
				// first + 1) and the last reversal is not done
				sv := g.sv(n.slots[fap], types[fap])
				cv := g.read_slot(n.slots[fcp], types[fcp])
				g.b.writeln('  if (lb${k}) { /* cxn loop bound */')
				g.b.writeln('    uint64_t* d_ = ((cxa*)${sv})->d; int64_t f_ = ${cv}; uint64_t a_ = d_[0];')
				g.b.writeln('    if (a_ != 0) for (;;) {')
				g.b.writeln('      if (*ctx->sig) return 1;')
				if native_loop_last_on {
					g.b.writeln('      if (d_[a_] == 0) { if (cxn_add_ovf(f_, 1, &f_)) return 1; break; } /* cxn loop last */')
				}
				g.b.writeln('      for (int64_t i_ = 0, j_ = (int64_t)a_; i_ < j_; i_++, j_--) { uint64_t x_ = d_[i_]; d_[i_] = d_[j_]; d_[j_] = x_; }')
				g.b.writeln('      if (cxn_add_ovf(f_, 1, &f_)) return 1;')
				g.b.writeln('      a_ = d_[0];')
				if !native_loop_last_on {
					g.b.writeln('      if (a_ == 0) break;')
				}
				g.b.writeln('    }')
				g.b.writeln('    r${k}_i = f_; goto L${k}_end;')
				g.b.writeln('  } /* cxn loop bound end */')
			}
			g.loops << NLoop{
				id:     k
				rt:     nty(.never)
				slots:  n.slots.clone()
				types:  types
				mk:     mk
				bq:     if mk != '' { 'lq${k}' } else { '' }
				key:    key
				empty:  empty
				ob:     ob
				hosts0: g.hosts.len
				lflags: lflags
				iflags: iflags
				rflags: rflags
				rks:    rks
			}
			lsk0 := g.lip_skip.len
			g.b.writeln('  L${k}_head: ;')
			if native_counted_on && cn_loop_counted(n) {
				// a loop bounded by its own counter ends by itself: no poll of the
				// signal word a round (cn_loop_counted)
				g.b.writeln('  /* cxn counted loop: no poll */')
			} else {
				g.b.writeln('  if (*ctx->sig) return 1;')
			}
			saved := g.st.clone()
			_, bt := g.gen(n.kids[n.kids.len - 1])
			g.st = saved.clone()
			g.lint = lint0.clone()
			if bt.k != .never {
				// the body answered a value: the walker refuses it by name
				g.b.writeln('  return 1;')
			}
			g.b.writeln('  L${k}_end: ;')
			lp := g.loops.pop()
			g.loop_owned = lo0.clone()
			g.loop_inpl = li0.clone()
			g.inpl_joins = ij0.clone()
			g.inpl_calls = ic0.clone()
			g.own_names = on0.clone()
			if lp.rt.k == .never || !g.ok {
				if g.lhint.len > nhint {
					// a `[]` loop name learned its array shape: again
					g.undo(sn)
					g.sink = sink0
					g.sunk = sunk0
					return g.gen(n)
				}
				return g.fail()
			}
			if lp.iflags.any(it != '') {
				// S1 (3): the loop allocates nothing but in its in-place joins'
				// join-as-before arms (and the carry itself): an in-place round
				// skips the carry
				mut skip := (g.lcr[k] or { []int{} }).clone()
				for j := lsk0; j + 1 < g.lip_skip.len; j += 2 {
					a, b := g.lip_skip[j], g.lip_skip[j + 1]
					if a >= mp1 && b <= g.b.len && ((g.b.after(a).starts_with('  /* cxn loop in-place */')
						&& g.b.after(b - 28).starts_with('/* cxn loop in-place end */'))
						|| (native_leaf_open_on && (g.b.after(a).starts_with('    /* cxn rec by value */')
						|| g.b.after(a).starts_with('  /* cxn loop break */')))) {
						skip << a
						skip << b
					}
				}
				lg := mk != '' && native_c_alloc_free(g.b.after(mp1), mp1, skip)
				g.tdecl << '  int lg${k} = ${if lg { 1 } else { 0 }};'
				// the RULE (22:40): every carried name a number or an array
				// the loop rearranges in place, nothing else allocated — no
				// mark at the entry (a join as before takes it late)
				mut lz := lg && native_loop_inplace_stack
				for i, t in types {
					if lp.iflags[i] == '' && t.k !in [.i64_, .f64_, .bool_] {
						lz = false
					}
				}
				if lz && mp1 > mp0 && mp1 <= g.b.len && g.b.after(mp0).starts_with('  ctx->mark(') {
					unsafe {
						mut bp := &u8(g.b.data)
						for q in mp0 .. mp1 {
							if bp[q] != `\n` {
								bp[q] = ` `
							}
						}
					}
				} else {
					lz = false
				}
				if mk != '' {
					g.tdecl << '  int lz${k} = ${if lz { 1 } else { 0 }};'
				}
			}
			g.lip_skip.trim(lsk0)
			if mk != '' {
				g.loop_drop_mark(k, mp0, mp1)
			}
			return 'r${k}_${lp.rt.suffix()}', lp.rt
		}
		.brk {
			if g.loops.len == 0 || n.kids.len != 1 {
				return g.fail()
			}
			// S9 (native_leaf_open_on): what the [break] makes is the loop's
			// answer, made once on the round that leaves — no turn's garbage, so
			// the loop's no-mark rule does not count it (lip_skip)
			bst := g.b.len
			if native_leaf_open_on {
				g.b.writeln('  /* cxn loop break */')
			}
			v, t := g.gen(n.kids[0])
			if !g.ok || t.k == .never {
				return g.fail()
			}
			li := g.loops.len - 1
			if g.loops[li].rt.k != .never && !ty_eq(g.loops[li].rt, t) {
				return g.fail()
			}
			id := g.loops[li].id
			if g.loops[li].rt.k == .never {
				g.tdecl << '  ${ctype(t)} r${id}_${t.suffix()} = 0;'
			}
			g.loops[li].rt = t
			g.b.writeln('  r${id}_${t.suffix()} = ${v}; goto L${id}_end;')
			if native_leaf_open_on {
				g.lip_skip << bst
				g.lip_skip << g.b.len
			}
			return '0', nty(.never)
		}
		.cont {
			if g.loops.len == 0 {
				return g.fail()
			}
			lp := g.loops[g.loops.len - 1]
			if n.kids.len == 0 {
				g.b.writeln('  goto L${lp.id}_head;')
				return '0', nty(.never)
			}
			if n.kids.len != lp.slots.len {
				g.b.writeln('  return 1;')
				return '0', nty(.never)
			}
			mut vals := []string{}
			mut ihits := []bool{}
			for i, kid in n.kids {
				g.inpl_hit = false
				mut rtv := ''
				if i < lp.rflags.len && lp.rflags[i] != '' {
					// S6 (addendum 5): the rotation by one, bound proved at the entry
					rtv = g.t(lp.types[i])
					sv := g.sv(lp.slots[i], lp.types[i])
					g.b.writeln('  if (${lp.rflags[i]}) { /* cxn loop bound: rotate */')
					g.b.writeln('    uint64_t* d_ = ((cxa*)${sv})->d; int64_t k_ = ${lp.rks[i]}; uint64_t x_ = d_[0]; for (int64_t q_ = 1; q_ < k_; q_++) d_[q_ - 1] = d_[q_]; d_[k_ - 1] = x_;')
					g.b.writeln('    ${rtv} = ((cxa*)${sv});')
					g.b.writeln('  } else {')
				}
				mut v, mut t := g.gen(kid)
				ihits << g.inpl_hit
				g.inpl_hit = false
				if g.ok && t.k == .opq && !t.errv && !t.merr && i < lp.types.len
					&& lp.types[i].k in [.str, .i64_, .f64_, .bool_] {
					// an opaque value bound for a loop name of a string or
					// scalar shape (a field of an impure def's answer —
					// reverse-complement's [continue … $b.text $b.last]:
					// https://github.com/cx-home/cx-private/issues/2052) is
					// read back in the name's shape (the 'id' site; a value
					// of any other shape leaves the run)
					ov := g.t(t)
					g.b.writeln('  ${ov} = ${v};')
					v, t = g.gen_host_vals([ov], [t], NHost{
						kind: 'id'
						tys:  [t]
						rt:   lp.types[i]
					})
				}
				if g.ok && !ty_eq(t, lp.types[i]) && i < lp.empty.len && lp.empty[i]
					&& lp.types[i].k == .tree && t.k == .arr && t.array {
					// the name started as `[]`: the loop is generated again
					// with it an empty array of this shape
					g.lhint['${lp.key}:${i}'] = t
				}
				if g.ok && !ty_eq(t, lp.types[i]) && g.why == '' {
					g.why = 'cont: value ${i + 1} ${t.key()} is not the loop name\'s ${lp.types[i].key()}'
				}
				if !g.ok || !ty_eq(t, lp.types[i]) {
					return g.fail()
				}
				// every value read before any loop name is assigned
				if rtv != '' {
					g.b.writeln('  ${rtv} = ${v};')
					g.b.writeln('  } /* cxn loop bound: rotate end */')
					vals << rtv
					continue
				}
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				vals << tv
			}
			if lp.ob != '' {
				// the round's opaque answers go; the opaque names' values are
				// put again at the entry length, in order
				mut ovs := [lp.ob]
				mut ots := [nty(.i64_)]
				mut ois := []int{}
				for i, t in lp.types {
					if t.k == .opq {
						ovs << vals[i]
						ots << t
						ois << i
					}
				}
				g.gen_host_vals(ovs, ots, NHost{
					kind: 'opack'
					tys:  ots
					rt:   nty(.i64_)
				})
				if !g.ok {
					return g.fail()
				}
				for j, i in ois {
					g.b.writeln('  ${vals[i]} = (uint64_t)(${lp.ob} + ${j});')
				}
			}
			if lp.mk != '' {
				mut lpc := lp
				lpc.force = g.hosts.len > lp.hosts0 && lp.types.any(ty_has_str(it))
				c0 := g.b.len
				// S1 (3): a round that rearranged every in-place name where it
				// lies made nothing new — no carry when the rest of the loop
				// allocates nothing either (lg<k>, set at the loop's end)
				mut ipc := []string{}
				for i, f in lp.iflags {
					if f != '' && ihits[i] {
						ipc << '${vals[i]} == ${g.sv(lp.slots[i], lp.types[i])}'
					}
				}
				mut wc := []string{}
				if ipc.len > 0 {
					wc << '!(lg${lp.id} && ${ipc.join(' && ')})'
				}
				if lp.iflags.any(it != '') {
					// a loop that took no mark carries only after a late one
					wc << '(!lz${lp.id} || lmk${lp.id})'
				}
				if wc.len > 0 {
					g.b.writeln('  if (${wc.join(' && ')}) {')
				}
				g.loop_compact(lpc, vals)
				if wc.len > 0 {
					g.b.writeln('  }')
				}
				mut rs := g.lcr[lp.id] or { []int{} }
				rs << c0
				rs << g.b.len
				g.lcr[lp.id] = rs
			}
			for i, s in lp.slots {
				g.b.writeln('  ${g.sv(s, lp.types[i])} = ${vals[i]};')
			}
			for f in lp.lflags {
				if f != '' {
					// the state is the round's own from here (cx-private#2051)
					g.b.writeln('  ${f} = 1;')
				}
			}
			for i, f in lp.iflags {
				if f == '' || (n.kids[i].k == .local && n.kids[i].slot == lp.slots[i]) {
					// the name kept: its flag stays
					continue
				}
				// the join's own array (the copy, or the copy rearranged) is
				// the loop's from here; any other value is not (cx-private#2120 S1)
				g.b.writeln('  ${f} = ${if ihits[i] { 1 } else { 0 }};')
			}
			g.b.writeln('  goto L${lp.id}_head;')
			return '0', nty(.never)
		}
		.logic {
			if n.name == 'not' {
				// [not X] over a bool (cx-private#1965), or over an opaque
				// value through the evaluator's EBV (cx-private#1982)
				v0, t0 := g.gen(n.kids[0])
				if !g.ok {
					return g.fail()
				}
				v := g.ebv(v0, t0)
				if !g.ok {
					return g.fail()
				}
				r := g.t(nty(.bool_))
				g.b.writeln('  ${r} = !(${v});')
				return r, nty(.bool_)
			}
			// [and] / [or] over bools, left to right, short-circuit
			r := g.t(nty(.bool_))
			decide := if n.name == 'or' { '1' } else { '0' }
			other := if n.name == 'or' { '0' } else { '1' }
			g.b.writeln('  ${r} = ${other};')
			saved := g.st.clone()
			mut opened := 0
			for kid in n.kids {
				v0, t0 := g.gen(kid)
				if !g.ok {
					return g.fail()
				}
				v := g.ebv(v0, t0)
				if !g.ok {
					return g.fail()
				}
				if n.name == 'or' {
					g.b.writeln('  if (${v}) { ${r} = ${decide}; } else {')
				} else {
					g.b.writeln('  if (!(${v})) { ${r} = ${decide}; } else {')
				}
				opened++
			}
			for _ in 0 .. opened {
				g.b.write_string('  }')
			}
			g.b.writeln('')
			g.st = saved.clone()
			return r, nty(.bool_)
		}
		.cast {
			v, t := g.gen(n.kids[0])
			if !g.ok || t.k == .never {
				return g.fail()
			}
			tag := if n.v.is_scalar_node() { n.v.scalar_value().string_value() } else { '' }
			if tag in ['float', ':float'] && (t.k == .i64_ || t.k == .f64_) {
				return widen(v, t), nty(.f64_)
			}
			if tag in ['int', ':int'] && t.k == .i64_ {
				return v, t
			}
			if tag in ['int', ':int'] && t.k == .str && g.hold > 0 && g.hnode == voidptr(n) {
				// [cast TEXT :int] that is an item the walker holds (NGen.hold,
				// hnode): a text that is no int answers an err the
				// walker keeps there, so the cast is the evaluator's
				// cast_value at a 'cast' host site whose answer may carry it
				// (gen_host_vals, NTy.merr; cx-core-code#304)
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'cast'
					knode: n.v
					tys:   [t]
					rt:    nty(.opq)
				})
			}
			if tag in ['int', ':int'] && t.k == .str {
				// [cast TEXT :int] (cx-private#2047: the cx pivots queries'
				// cb-days refused at cast): a sign and 1–18 decimal digits,
				// nothing else, read in place as parse_int_string's
				// plain_decimal_i64 reads it; any other text (space to trim,
				// a 0x / 0o / 0b prefix, '_', 19 digits, not a number) is the
				// evaluator's cast_value at a 'cast' host site — an int, or
				// an err that bails as every err answer does
				sv := g.t(nty(.str))
				ok := g.t(nty(.i64_))
				r := g.t(nty(.i64_))
				g.b.writeln('  ${sv} = ${v}; ${ok} = 0; ${r} = 0;')
				g.b.writeln('  { const uint8_t* p_ = ${sv}->p; int64_t n_ = ${sv}->n, i_ = 0, v_ = 0; int ng_ = 0;')
				g.b.writeln('    if (n_ > 0 && (p_[0] == 43 || p_[0] == 45)) { ng_ = p_[0] == 45; i_ = 1; }')
				g.b.writeln('    if (n_ - i_ >= 1 && n_ - i_ <= 18) { ${ok} = 1;')
				g.b.writeln('      for (; i_ < n_; i_++) { uint8_t c_ = p_[i_]; if (c_ < 48 || c_ > 57) { ${ok} = 0; break; } v_ = v_ * 10 + (int64_t)(c_ - 48); }')
				g.b.writeln('      if (${ok}) ${r} = ng_ ? -v_ : v_; } }')
				g.b.writeln('  if (!${ok}) {')
				hv, _ := g.gen_host_vals([sv], [t], NHost{
					kind:  'cast'
					knode: n.v
					tys:   [t]
					rt:    nty(.i64_)
				})
				if !g.ok {
					return g.fail()
				}
				g.b.writeln('  ${r} = ${hv}; }')
				return r, nty(.i64_)
			}
			if tag in ['float', ':float'] && t.k == .str {
				// [cast TEXT :float] (cx-core-code#270: the cx pivots kernels'
				// load casts every numeric cell): the evaluator's cast_value
				// at a 'cast' host site, its answer a float; a text that is
				// no float answers an err that bails as every err answer does
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'cast'
					knode: n.v
					tys:   [t]
					rt:    nty(.f64_)
				})
			}
			if tag in ['bigint', ':bigint'] && (t.k == .i64_ || (t.k == .opq && !t.errv)) {
				// [cast N :bigint] (cx-private#2046 item I): the evaluator's
				// cast_value through ctx->hcall, its answer an opaque number
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'cast'
					knode: n.v
					tys:   [t]
					rt:    nty_num()
				})
			}
			if tag in ['float', ':float', 'int', ':int'] && t.k == .opq && !t.errv && !t.merr
				&& !t.num {
				// [cast V :float] / [cast V :int] of an opaque value that is no
				// err (a cell of an .fcomp answer's row: the cx pivots queries'
				// cb-cell, cx-private#2047): the evaluator's cast_value at a
				// 'cast' host site, read as a float / an int — an err it
				// answers bails as every err answer does
				tv := g.t(t)
				g.b.writeln('  ${tv} = ${v};')
				return g.gen_host_vals([tv], [t], NHost{
					kind:  'cast'
					knode: n.v
					tys:   [t]
					rt:    nty(if tag in ['float', ':float'] { NK.f64_ } else { NK.i64_ })
				})
			}
			return g.fail()
		}
		.call_b {
			return g.gen_call_b(n)
		}
		.call_d {
			return g.gen_call_d(n)
		}
		.for_ {
			return g.gen_for(n.fr)
		}
		.reduce {
			return g.gen_reduce(n)
		}
		.match_ {
			// not a catching form (cx-private#2048 piece 3): gen_match takes a
			// native scalar, string or collection subject only — never an err
			// (an opaque subject refuses) — so no arm can catch an err an
			// effect answered (arm-cx.cx's op dispatches on its row name)
			return g.gen_match(n)
		}
		.str_ {
			return g.gen_str(n)
		}
		.region {
			// a policy form's logged region (DESIGN-413 R) is the compiled
			// tree's alone: the native backend takes no such body
			return g.fail()
		}
		.fcomp {
			// a comprehension over columnar data (CCtx.col_comp,
			// cx-private#2047): the holes' values in their native shapes,
			// then an 'fcomp' host site (gen_fcomp). A stream reader call's
			// join over a line chain (CN.alt) is ONE native loop first
			// (gen_ljoin, https://github.com/cx-home/cx-private/issues/2121),
			// this site its off arm
			if !isnil(n.c.alt) {
				mut jn := n.c.alt
				mut cs := 0
				if jn.k == .call_d && jn.kids.len == 1 && !isnil(jn.kids[0])
					&& jn.kids[0].k == .call_d {
					if g.fstr_fwd(jn, 'str-upper', 1) {
						cs = 1
						jn = jn.kids[0]
					} else if g.fstr_fwd(jn, 'str-lower', 1) {
						cs = 2
						jn = jn.kids[0]
					}
				}
				if jn.k == .call_d && g.fstr_fwd(jn, 'str-join', 2) {
					lok, lr, lt := g.gen_ljoin(jn, cs, n)
					if lok {
						return lr, lt
					}
					if !g.ok {
						return g.fail()
					}
				}
			}
			return g.gen_fcomp(n, unsafe { nil })
		}
		.wlit {
			if n.c.keys.len > 0 {
				// the literal's holes read the def's names (wlit_holes,
				// cx-private#2047): their values in their native shapes, bound
				// by the host around the walker's eval_literal
				mut vals := []string{}
				mut tys := []&NTy{}
				mut cfree := []string{cap: n.c.keys.len}
				for i, kd in n.kids {
					if n.c.kinds.len > i && n.c.kinds[i] == 'bare' {
						// a bare const name (wlit_holes): bound when a scope
						// holds it; a word no scope binds is left to
						// eval_literal, which reads it as its text
						sp := g.snap()
						v, t := g.gen(kd)
						if !g.ok || t.k == .never {
							g.undo(sp)
							g.ok = true
							continue
						}
						tv := g.t(t)
						g.b.writeln('  ${tv} = ${v};')
						vals << tv
						tys << t
						cfree << n.c.keys[i]
						continue
					}
					// a .local slot or a .free name (the capture, the
					// defining scope), as the compiled tree reads it
					v, t := g.gen(kd)
					if !g.ok || t.k == .never {
						return g.fail()
					}
					tv := g.t(t)
					g.b.writeln('  ${tv} = ${v};')
					vals << tv
					tys << t
					cfree << n.c.keys[i]
				}
				return g.gen_host_vals(vals, tys, NHost{
					kind:  'wlit'
					ds:    g.ds
					kast:  n.c.asts
					cfree: cfree
					tys:   tys
					rt:    nty(.opq)
				})
			}
			// the compiled tree's constant literal (cx-private#1974):
			// eval_literal's per call, opaque here (cx-private#1975)
			return g.gen_host_vals([]string{}, []&NTy{}, NHost{
				kind: 'wlit'
				ds:   g.ds
				kast: n.c.asts
				rt:   nty(.opq)
			})
		}
		.else_ {
			g.ncatch++
			// [?else E D] (cx-private#1981): a native value is never absent and
			// never an err (a failing operation leaves the whole call to the
			// compiled tree, whose bail gives eval_else the case), so E of a
			// native kind is the answer; an opaque E (possibly absent) stays
			// the compiled tree's
			v, t := g.gen(n.kids[0])
			if !g.ok || t.k == .never {
				return g.fail()
			}
			if t.k != .opq && !(t.k == .arr && !t.array) {
				return v, t
			}
			// an opaque value, or a sequence (empty is absent:
			// is_empty_absence) — eval_else's test through the evaluator, D
			// only when E is absent (cx-private#1992); E answers in D's shape
			// (read back through the evaluator when D's is not E's: a value of
			// another shape leaves the call to the compiled tree)
			if t.errv {
				g.why = 'else_ over an err'
				return g.fail()
			}
			ev := g.t(t)
			g.b.writeln('  ${ev} = ${v};')
			ab, _ := g.gen_host_vals([ev], [t], NHost{
				kind: 'absent'
				tys:  [t]
				rt:   nty(.bool_)
			})
			if !g.ok {
				return g.fail()
			}
			c := g.t(nty(.bool_))
			g.b.writeln('  ${c} = ${ab};')
			saved := g.st.clone()
			g.b.writeln('  if (${c}) {')
			d, td := g.gen(n.kids[1])
			mut holder := ''
			if g.ok && td.k != .never {
				holder = g.t(td)
				g.b.writeln('  ${holder} = ${d};')
			}
			g.st = saved.clone()
			if !g.ok {
				return g.fail()
			}
			if td.k == .never {
				// D bails: E when present
				g.b.writeln('  }')
				return ev, t
			}
			g.b.writeln('  } else {')
			if ty_eq(td, t) {
				g.b.writeln('  ${holder} = ${ev};')
			} else {
				iv, _ := g.gen_host_vals([ev], [t], NHost{
					kind: 'id'
					tys:  [t]
					rt:   td
				})
				if !g.ok {
					return g.fail()
				}
				g.b.writeln('  ${holder} = ${iv};')
			}
			g.b.writeln('  }')
			g.st = saved.clone()
			return holder, td
		}
		.scan_seq, .to_seq, .iter_ {
			// a future run in place (compiled_def.v async_admits,
			// cx-private#2046 family C, futures): [?async BODY] is BODY's
			// native value where it stands, [?await] reads it back; a body
			// answering anything but a scalar, a string, an array or a record
			// (piece 6; an err, a tuple — the multi-value answer the walker's
			// spawn normalises — or an opaque value) keeps the tree
			if n.k == .iter_ && n.name == 'await' && n.kids.len == 1 && n.kids[0].k == .local
				&& (n.kids[0].slot + g.soff) in g.afut {
				// a future on a thread (gen_async_thread): joined at its first
				// [?await], its answer written into its [?let] slot
				af := g.afut[n.kids[0].slot + g.soff] or { panic('native: no future on a thread at slot ${n.kids[0].slot + g.soff}') }
				g.b.writeln('  if (${af.h}) { uint64_t ${af.h}_r = 0; if (ctx->asyw == 0 || ctx->asyw(ctx, ${af.h}, &${af.h}_r)) return 1; ${af.h} = 0; ${af.r} = ${dec('${af.h}_r',
					af.t)}; }')
				g.write_slot(n.kids[0].slot, af.t, af.r)
				return g.gen(n.kids[0])
			}
			if n.k == .iter_ && n.name in ['async', 'await'] && n.kids.len == 1 {
				fv, ft := g.gen(n.kids[0])
				if !g.ok || ft.k == .never {
					return g.fail()
				}
				if n.name == 'async' && (ft.errv || !(ft.scalar() || native_async_kept(ft))) {
					g.why = '[?async] answering ${ft.k}'
					return g.fail()
				}
				return fv, ft
			}
			// [?take N S] / [?drop N S] over a native collection, and
			// [?to-array E] / [?to-sequence E] of one: copied natively
			// (gen_take_drop, gen_to_seq_copy; cx-private#2046: n-body's
			// offset; a [?map] source keeps its loop below); anything else stays the
			// compiled tree's host site
			if n.k == .iter_ && n.name in ['take', 'drop'] && n.kids.len == 2 {
				sn := g.snap()
				v, t := g.gen_take_drop(n)
				if g.ok {
					return v, t
				}
				g.undo(sn)
			}
			// [?take-while] / [?drop-while] (while_lazy's node) and a [?drop
			// N S] over an opaque source: the walker's own lazy iterator,
			// built from native values (gen_lazy_iter, cx-private#2046)
			if n.k == .iter_ && ((n.name == 'map_lazy' && n.c.kinds.len == 1)
				|| (n.name == 'drop' && n.kids.len == 2)) {
				sn := g.snap()
				v, t := g.gen_lazy_iter(n)
				if g.ok {
					return v, t
				}
				g.undo(sn)
			}
			if n.k == .to_seq && n.name in ['array', ''] && n.kids.len == 1
				&& !(n.kids[0].k == .iter_ && n.kids[0].name in ['map_par', 'map_lazy']) {
				sn := g.snap()
				v, t := g.gen_to_seq_copy(n)
				if g.ok {
					return v, t
				}
				g.undo(sn)
			}
			// [?to-array [?map SOURCE [using [?fn ($x) BODY]] [par]?]]: the
			// loop map_as_for compiled beside it, [?for-array [in $x SOURCE]
			// [yield BODY]] — the same items in the same order (cx-core-code#169:
			// spectral-norm's rows ran as one native call each through the
			// evaluator's par_map, the vector converted per call and worker)
			if n.k == .to_seq && n.name == 'array' && n.kids.len == 1 && n.kids[0].k == .iter_
				&& n.kids[0].name in ['map_par', 'map_lazy'] && !isnil(n.kids[0].fr) {
				g.mapfor = voidptr(n.kids[0].fr)
				// a [par] map whose body loops keeps the evaluator's par_map
				// (its workers) above native_map_par_min items, the loop at
				// or below it
				if n.kids[0].name == 'map_par' {
					sp := g.snap()
					pv, pt := g.gen_map_loop_or_par(n, n.kids[0], false)
					if g.ok {
						if native_trace {
							native_tr('cx-native: map as a loop')
							native_tr('cx-native: map as a loop, [par] above ${native_map_par_min} items')
						}
						return pv, pt
					}
					g.undo(sp)
				}
				// a body outside the native subset leaves the map to the
				// compiled tree as before: what the try generated is undone
				sn := g.snap()
				v, t := g.gen_for(n.kids[0].fr)
				if g.ok {
					if native_trace {
						native_tr('cx-native: map as a loop')
					}
					return v, t
				}
				g.undo(sn)
			}
			// a bare [par] map's value — [?splice]d into a list, handed to a
			// def, bound in a [?let] (cx-private#2046 family C: binary-trees
			// :35, mandelbrot :36, fannkuch-redux :44, regex-redux :20 fell
			// back at '(host site N: iter_ map_par)') — is the loop
			// map_as_for / map_partial_as_for compiled beside it: the same
			// items in the same order, answered as the `(…)` sequence the
			// walker's eager iterator reads as. A body that loops or makes an
			// effect call runs the native parallel loop above the bound with
			// the serial native loop as its fallback, never the compiled
			// tree's par_map (whose answer is the iterator, not the items)
			if n.k == .iter_ && n.name == 'map_par' && n.kids.len >= 1 && !isnil(n.fr) {
				g.mapfor = voidptr(n.fr)
				sp := g.snap()
				pv, pt := g.gen_map_loop_or_par(n, n, true)
				if g.ok && pt.k == .arr {
					if native_trace {
						native_tr('cx-native: [par] map value as a loop, [par] above ${native_map_par_min} items')
					}
					return pv, nty_par_map_seq(pt)
				}
				g.undo(sp)
				sn := g.snap()
				v, t := g.gen_for(n.fr)
				if g.ok && t.k == .arr {
					if native_trace {
						native_tr('cx-native: [par] map value as a loop')
					}
					return v, nty_par_map_seq(t)
				}
				g.undo(sn)
			}
			// a bare [?map … [par]] value (cx-private#2046: fannkuch-redux's
			// combine over main's [par] map ran through the evaluator, `for_
			// over o`): the compiled tree runs the map as before, and its
			// answer — an eager iterator, every item computed — is read as a
			// sequence of the map's loop shape, so a def given it takes a
			// sequence natively; handed back unchanged it is that very
			// iterator (the conversion notes the node it was read from). A
			// loop that does not compile, or an item of another shape, keeps
			// the answer opaque.
			// cx-private#2051: a call of a [?let]-bound [?fn] value the let
			// recorded (g.fnv: its every read is a call) is the body inlined
			if n.k == .iter_ && n.name == 'call_l' && n.kids.len > 0 && n.kids[0].k == .local {
				if fv := g.fnv[n.kids[0].slot] {
					return g.gen_fn_inline(fv, n.kids[1..])
				}
			}
			// [?to-sequence E] / [?to-array E] over a native sequence or
			// array: the same items under the answer's marker (offset's
			// [?to-array (REC, [?splice [?drop 1 $bodies]])])
			if n.k == .to_seq && n.kids.len == 1 {
				sq := g.snap()
				v, t := g.gen(n.kids[0])
				if g.ok && t.k == .arr && !t.errv && !isnil(t.elem) && !ty_has_opq(t) {
					arr := n.name == 'array'
					return v, &NTy{
						k:     .arr
						keys:  t.keys
						fts:   t.fts
						elem:  t.elem
						array: arr
						mark:  if arr { arr_marker_name } else { seq_marker_name }
					}
				}
				g.undo(sq)
			}
			if n.k == .iter_ && n.name == 'map_par' && !isnil(n.fr) {
				sq := g.snap()
				_, lt := g.gen_for(n.fr)
				lok := g.ok && lt.k == .arr && !lt.errv && !isnil(lt.elem) && !ty_has_opq(lt)
				g.undo(sq)
				if lok {
					st := &NTy{
						k:     .arr
						keys:  lt.keys
						fts:   lt.fts
						elem:  lt.elem
						array: false
					}
					v, t := g.gen_cn_host_rt(n, st)
					if g.ok {
						if native_trace {
							native_tr('cx-native: [par] map answer read as a sequence')
						}
						return v, t
					}
					g.undo(sq)
				}
			}
			if n.k == .to_seq && n.name == '' && n.kids.len == 1 && n.kids[0].k == .for_ {
				// [?to-sequence [?for …]] (CN.name '': [?to-array]'s is 'array';
				// cx-private#2048 piece 3, arm-cx.cx's
				// load): the comprehension's own sequence, its items as they
				// are (exec_to_seq's copy of a plain sequence), marked a
				// sequence — native code, not a compiled-tree node beside an
				// effect call (cx-private#2055 refuses that unit)
				sq := g.snap()
				nf, nc := g.neff, g.ncatch
				v, t := g.gen(n.kids[0])
				if g.ok && t.k == .arr && !t.array {
					return v, &NTy{
						k:     .arr
						keys:  t.keys
						fts:   t.fts
						elem:  t.elem
						array: false
						mark:  seq_marker_name
					}
				}
				g.undo(sq)
				g.neff, g.ncatch = nf, nc
			}
			return g.gen_cn_host(n)
		}
	}
}

// nty_par_map_seq: the shape of a bare [par] map's items, the collection its
// loop built (an array, map_as_for's form) read as the `(…)` sequence the
// walker's eager iterator answers (exec_to_seq: its memo under
// seq_marker_name) — the same C value, the array verbs not taking it
//
// Marked native_par_iter_mark: read back to the host unchanged (a def's
// answer, a host call's argument, a record field) it is the eager iterator
// the walker's [par] map answers (mk_eager_iterator: every item computed, its
// memo the items), so [$kind-of] reads :iterator as in the walker
// (native_par_map_arg_test); a collection built from it takes its own mark
fn nty_par_map_seq(t &NTy) &NTy {
	return &NTy{
		...t
		array: false
		mark:  native_par_iter_mark
	}
}

// native_par_iter_mark: the NTy.mark of a bare [par] map's items computed in
// native code (nty_par_map_seq) — from_native answers them as an eager
// iterator, not an element
const native_par_iter_mark = '__cx_par_iter__'

// gen_take_drop is exec_iter's [?take N S] / [?drop N S] over a native
// collection S and an int N: a new native sequence of S's items from
// min(N, len) on (drop) or of its first min(N, len) (take) — the walker's
// combinator answers a plain sequence whatever S was. A negative count bails,
// as the compiled tree does (the walker answers its own refusal); a count that
// is no int or a source that is no native collection is refused here, and the
// node stays the compiled tree's host site.
fn (mut g NGen) gen_take_drop(n &CN) (string, &NTy) {
	cv, ct := g.gen(n.kids[0])
	if !g.ok || ct.k != .i64_ {
		return g.fail()
	}
	tc := g.t(ct)
	g.b.writeln('  ${tc} = ${cv};')
	sv, st := g.gen(n.kids[1])
	if !g.ok || st.k != .arr || isnil(st.elem) || st.elem.k == .never {
		return g.fail()
	}
	ts := g.t(st)
	g.b.writeln('  ${ts} = ${sv};')
	g.b.writeln('  if (${tc} < 0) return 1;')
	rt := &NTy{
		k:     .arr
		keys:  st.keys
		fts:   st.fts
		elem:  st.elem
		array: false
		mark:  seq_marker_name
	}
	lo := g.t(nty(.i64_))
	ln := g.t(nty(.i64_))
	if n.name == 'drop' {
		g.b.writeln('  ${lo} = ${tc} < ${ts}->n ? ${tc} : ${ts}->n; ${ln} = ${ts}->n - ${lo};')
	} else {
		g.b.writeln('  ${lo} = 0; ${ln} = ${tc} < ${ts}->n ? ${tc} : ${ts}->n;')
	}
	r := g.t(rt)
	g.b.writeln('  ${r} = cxn_arr(ctx, ${ln}); if (!${r}) return 1;')
	g.b.writeln('  { int64_t k_; for (k_ = 0; k_ < ${ln}; k_++) ${r}->d[k_] = ${ts}->d[${lo} + k_]; ${r}->n = ${ln}; }')
	return r, rt
}

// gen_lazy_iter is a lazy iterator node's value built from native values
// (cx-private#2046, k-nucleotide's dna: the chain ran as the compiled tree's
// host site, 'iter_ map_lazy' / 'iter_ drop'). A [?take-while S [using F]] /
// [?drop-while …] (while_lazy's node: kinds [mode]) takes S — a native
// collection or an opaque value — and the slots F captures from; a [?drop N
// S] takes an int N and an opaque S (a native collection is gen_take_drop's).
// The host (native_lazy_iter_host) answers what the compiled tree answers
// (while_lazy_value / drop_lazy_value): the walker's own lazy filter / drop
// iterator over S, opaque, never collected (cx-examples#249) — the source
// written in place as a combinator owned as the compiled tree owns it.
@[noinline]
fn (mut g NGen) gen_lazy_iter(n &CN) (string, &NTy) {
	mut cdp := g.root
	if g.inl.len > 0 {
		cdp = g.inl[g.inl.len - 1]
	}
	if isnil(cdp) {
		g.why = 'iter_ ${n.name}: no compiled def'
		return g.fail()
	}
	cd := unsafe { &CompiledDef(cdp) }
	if n.name == 'drop' {
		cv, ct := g.gen(n.kids[0])
		if !g.ok || ct.k != .i64_ {
			return g.fail()
		}
		tc := g.t(ct)
		g.b.writeln('  ${tc} = ${cv};')
		sv, st := g.gen(n.kids[1])
		if !g.ok || st.k != .opq {
			return g.fail()
		}
		ts := g.t(st)
		g.b.writeln('  ${ts} = ${sv};')
		g.b.writeln('  if (${tc} < 0) return 1;')
		return g.gen_host_vals([tc, ts], [ct, st], NHost{
			kind: 'dlazy'
			cn:   n
			cd:   cd
			ds:   g.ds
			tys:  [ct, st]
			rt:   nty(.opq)
		})
	}
	if n.c.kinds.len != 1 || n.c.kinds[0] !in ['take-while', 'drop-while'] || n.kids.len != 1
		|| n.c.asts.len < 2 || n.slot == 1 {
		return g.fail()
	}
	if !isnil(g.cap) || !isnil(g.host) {
		g.why = 'iter_ ${n.c.kinds[0]}: a closure built under captures'
		return g.fail()
	}
	sv, st := g.gen(n.kids[0])
	if !g.ok || st.k !in [.opq, .arr] {
		return g.fail()
	}
	ts := g.t(st)
	g.b.writeln('  ${ts} = ${sv};')
	mut vals := [ts]
	mut tys := [st]
	mut hslots := []int{}
	for sl in n.slots {
		if sl in hslots || sl >= cd.nslots {
			continue
		}
		if sl in g.fnv {
			g.why = 'iter_ ${n.c.kinds[0]}: captures an inlined [?fn] value'
			return g.fail()
		}
		if lit := g.plit[sl] {
			lv, lt := g.gen(lit)
			if !g.ok || lt.k == .never {
				return g.fail()
			}
			g.plit.delete(sl)
			g.write_slot(sl, lt, lv)
		}
		t := g.sty(sl) or { continue }
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${g.sv(sl, t)};')
		vals << tv
		tys << t
		hslots << sl
	}
	return g.gen_host_vals(vals, tys, NHost{
		kind:   'wlazy'
		cn:     n
		cd:     cd
		ds:     g.ds
		cslots: hslots
		tys:    tys
		rt:     nty(.opq)
	})
}

// native_lazy_iter_host answers gen_lazy_iter's host site: KNODES are the
// source (a [?drop]'s count first), then the captured slots' values
@[noinline]
fn native_lazy_iter_host(h NHost, knodes []cx.Node, envp &MatchEnv) ?cx.Node {
	if isnil(h.cn) || isnil(h.cd) || isnil(h.ds) || isnil(envp) {
		return none
	}
	mut env := unsafe { *envp }
	if isnil(env.state) || env.state.fn_capture_all {
		return none
	}
	mut r := CRun{
		ds: h.ds
		cd: h.cd
	}
	if h.kind == 'dlazy' {
		// over a value that is no iterator the compiled tree's forced drop
		// (exec_iter) answers
		if knodes.len != 2 || !knodes[1].is_iterator_node() {
			return none
		}
		cnt := scalar_int(knodes[0]) or { return none }
		v, c := r.drop_lazy_value(h.cn, knodes[1], cnt, mut env)
		if c != .val {
			return none
		}
		return v
	}
	if knodes.len != 1 + h.cslots.len {
		return none
	}
	r.slots = []cx.Node{len: h.cd.nslots}
	for i, sl in h.cslots {
		r.slots[sl] = knodes[1 + i]
	}
	anon, ok := r.lambda_closure(h.cn, mut env)
	if !ok {
		return none
	}
	v, c := r.while_lazy_value(h.cn, knodes[0], mk_closure_value(anon), mut env)
	if c != .val {
		return none
	}
	return v
}

// gen_fcomp is an .fcomp node's 'fcomp' host site (CCtx.col_comp,
// cx-private#2047): the holes' values in their native shapes, then the
// interpreter's evaluation of it through the columnar engine
// (native_host_call_x). Its reader's pulls are effects: it counts as an effect
// site of the unit (NGen.neff), so the unit's rules hold for it as for an 'eff'
// site (cx-private#2055). Under NGen.hold its opaque answer may be an err, kept
// as the item as an 'eff' site's is (gen_host_vals, NTy.merr). RT0 (nil: opaque)
// is the shape the answer is read in — gen_ljoin's off arm reads its string.
fn (mut g NGen) gen_fcomp(n &CN, rt0 &NTy) (string, &NTy) {
	mut vals := []string{}
	mut tys := []&NTy{}
	for kd in n.kids {
		v, t := g.gen(kd)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		vals << tv
		tys << t
	}
	g.neff++
	// a [?to-array]'s answer is a list the interpreter made (NTy.olst)
	mut olst := false
	if n.c.asts.len == 1 {
		a0 := n.c.asts[0]
		if a0 is cx.ProgramDirective {
			olst = a0.name == 'to-array'
		}
	}
	// the node and the def it is a node of: a record names it by its
	// place in the unit's own tree (rec_cn; cx-core-code#268:
	// k-nucleotide's dna/1)
	mut fcdp := g.root
	if g.inl.len > 0 {
		fcdp = g.inl[g.inl.len - 1]
	}
	return g.gen_host_vals(vals, tys, NHost{
		kind:  'fcomp'
		cn:    n
		cd:    unsafe { &CompiledDef(fcdp) }
		kast:  n.c.asts
		klet:  n.c.klet
		cfree: n.c.keys
		tys:   tys
		rt:    if isnil(rt0) {
			&NTy{
				k:    .opq
				olst: olst
			}
		} else {
			rt0
		}
	})
}

// gen_ljoin: N is `[$str:join CHAIN SEP]` (str:join's forward) where CHAIN is
// [?take-while S [using [?fn ($l) P]]], [?drop-while …] and [?drop K S] over one
// another, innermost a name holding the lines — an opaque source (the input's
// [$io:line-iter], k-nucleotide's dna) or a native sequence of strings — and
// every predicate's body compiled in place (while_lazy's CN.fbody). It is ONE
// native loop (https://github.com/cx-home/cx-private/issues/2121, S2): each line
// goes through the stages innermost first, as the walker's lazy filters pull it
// (a drop-while skips while its predicate holds, a drop skips K, a take-while
// ends the walk at the first line its predicate refuses — that line pulled, as
// the walker pulls it), the kept lines written into one buffer with SEP between.
// No walker iterator pull and no closure call a line: an opaque source is read
// by an 'lblk' host site a block (native_lblk_host — about 1 MB of whole lines
// off a file handle's own read-ahead, else one item a pull through the walker's
// own iteration), the lines split by memchr. With SEP at most one byte over a
// file the answer is written into one arena block of the file's rest (the
// untouched part never resident), else a growing buffer copied once. The host's
// first call answers 0 under CX_NATIVE_LINE_JOIN=0 (read at the site, so one
// executable gives both arms): then the compiled tree's own join of N runs (a
// 'cn' site) — the walker's chain as before. Answers false, the text taken
// back, for any other shape.
fn (mut g NGen) gen_ljoin(n &CN, cs int, offn &CN) (bool, string, &NTy) {
	none_ := nty(.never)
	if n.kids.len != 2 || isnil(n.kids[0]) {
		return false, '', none_
	}
	if native_trace && n.kids[0].k == .iter_ {
		native_tr('cx-native: line join? ${cn_desc(n.kids[0])}')
	}
	mut stages := []&CN{}
	mut cur := n.kids[0]
	for !isnil(cur) && cur.k == .iter_ {
		if cur.name == 'map_lazy' && cur.c.kinds.len == 1
			&& cur.c.kinds[0] in ['take-while', 'drop-while'] && cur.kids.len == 1
			&& !isnil(cur.c.fbody) && cur.c.pslots.len == 1 {
			stages << cur
			cur = cur.kids[0]
			continue
		}
		if cur.name == 'drop' && cur.kids.len == 2 && !isnil(cur.kids[0])
			&& cur.kids[0].k in [CK.lit, .local] {
			stages << cur
			cur = cur.kids[1]
			continue
		}
		break
	}
	if g_native_gen_noljinl && g.inl.len > 0 {
		if native_trace {
			native_tr('cx-native: line join refused: inside an inline beside a site that may leave the run (its def keeps it)')
		}
		return false, '', none_
	}
	if stages.len == 0 || !stages.any(it.name == 'map_lazy') || isnil(cur)
		|| cur.k !in [CK.local, .free] {
		if native_trace {
			native_tr('cx-native: line join refused: the chain (${stages.len} stage(s), ${if isnil(cur) {
				'nil'
			} else {
				cn_desc(cur) + ' ' + cur.k.str() + ' fbody ' + (!isnil(cur.c.fbody)).str()
			}})')
		}
		return false, '', none_
	}
	sp := g.snap()
	nf, nc := g.neff, g.ncatch
	lpn0 := g.lpn
	// the counts as written (outer first), the source, then the separator
	mut cnt := map[int]string{}
	for i, st in stages {
		if st.name != 'drop' {
			continue
		}
		cv, ct := g.gen(st.kids[0])
		if !g.ok || ct.k != .i64_ {
			g.nok()
			break
		}
		tc := g.t(ct)
		g.b.writeln('  ${tc} = ${cv};')
		g.b.writeln('  if (${tc} < 0) return 1;')
		cnt[i] = tc
	}
	mut sv := ''
	mut sty := none_
	if g.ok {
		sv, sty = g.gen(cur)
	}
	opq := g.ok && sty.k == .opq && !sty.errv && !sty.merr && !sty.num && sty.atom == ''
	arr := g.ok && sty.k == .arr && !isnil(sty.elem) && sty.elem.k == .str
	mut ts := ''
	mut tp := ''
	if g.ok && (opq || arr) {
		ts = g.t(sty)
		g.b.writeln('  ${ts} = ${sv};')
		pv, pt := g.gen(n.kids[1])
		if g.ok && pt.k == .str {
			tp = g.t(pt)
			g.b.writeln('  ${tp} = ${pv};')
		} else {
			g.nok()
		}
	} else {
		g.nok()
	}
	if !g.ok {
		if native_trace {
			native_tr('cx-native: line join refused: the source or separator (${sty.key()}; ${g.why})')
		}
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		g.lpn = lpn0
		return false, '', none_
	}
	g.fid++
	k := g.fid
	r := g.t(nty(.str))
	mut dw := map[int]string{}
	for i, st in stages {
		if st.name == 'map_lazy' && st.c.kinds[0] == 'drop-while' {
			d := g.t(nty(.i64_))
			g.b.writeln('  ${d} = 1;')
			dw[i] = d
		}
	}
	bp := g.t(nty(.i64_))
	used := g.t(nty(.i64_))
	ph := g.t(nty(.i64_))
	nl := g.t(nty(.i64_))
	g.b.writeln('  /* cxn ljoin */')
	g.b.writeln('  { typedef struct { const uint8_t* p; int64_t n; int64_t one; int64_t rem; } cxlb${k};')
	g.b.writeln('    cxlb${k}* B${k} = 0; cxs lv${k}; uint8_t* ob${k} = 0; int64_t on${k} = 0, oc${k} = 0, ar${k} = 0, nk${k} = 0, done${k} = 0, off${k} = 0; uint8_t hi${k} = 0; (void)hi${k};')
	g.b.writeln('    const uint8_t* q${k} = 0; const uint8_t* e${k} = 0; (void)B${k}; (void)q${k}; (void)e${k}; (void)off${k};')
	g.b.writeln('  ${bp} = 0; ${used} = 0; ${ph} = 0; ${nl} = 0;')
	g.lpn++
	if opq {
		// the source's pulls are effects: a bail after the first one is refused
		g.neff++
		if g.inl.len > 0 {
			g.ljinl++
		}
		g.b.writeln('  for (;;) {')
		g.b.writeln('  if (*ctx->sig) return 1;')
		hv, _ := g.gen_host_vals([ts, bp, used, ph, nl], [sty, nty(.i64_), nty(.i64_), nty(.i64_),
			nty(.i64_)], NHost{
			kind: 'lblk'
			tys:  [sty, nty(.i64_), nty(.i64_), nty(.i64_), nty(.i64_)]
			rt:   nty(.i64_)
		})
		if g.ok {
			g.b.writeln('  if (${ph} == 0 && ${hv} == 0) { off${k} = 1; break; }')
			g.b.writeln('  if (${ph} == 2) break;')
			g.b.writeln('  ${bp} = ${hv}; ${ph} = 1; B${k} = (cxlb${k}*)(uintptr_t)${hv};')
			g.b.writeln('  if (B${k}->n == 0) { ${used} = 0; ${ph} = 2; continue; }')
			g.b.writeln('  if (!ob${k} && B${k}->rem > 0 && ${tp}->n <= 1) { cxs* rs_ = (cxs*)cxn_alloc(ctx, 16 + B${k}->rem); if (rs_) { ${r} = rs_; ob${k} = (uint8_t*)(rs_ + 1); oc${k} = B${k}->rem; ar${k} = 1; } }')
			g.b.writeln('  q${k} = B${k}->p; e${k} = q${k} + B${k}->n;')
			g.b.writeln('  while (q${k} < e${k}) {')
			g.b.writeln('    const uint8_t* ls_ = q${k}; int64_t ll_;')
			g.b.writeln('    if (B${k}->one) { ll_ = e${k} - q${k}; q${k} = e${k}; } else { const uint8_t* nl_ = (const uint8_t*)memchr(q${k}, 10, (size_t)(e${k} - q${k})); if (nl_) { ll_ = nl_ - q${k}; q${k} = nl_ + 1; } else { ll_ = e${k} - q${k}; q${k} = e${k}; } if (ll_ > 0 && ls_[ll_ - 1] == 13) ll_--; }')
			g.gen_ljoin_line(k, stages, cnt, dw, tp, r, nl, cs)
			g.b.writeln('    if (done${k}) break;')
			g.b.writeln('  }')
			g.b.writeln('  ${used} = q${k} - B${k}->p; if (done${k}) ${ph} = 2;')
			g.b.writeln('  }')
		}
	} else {
		ii := g.t(nty(.i64_))
		g.b.writeln('  for (${ii} = 0; ${ii} < ${ts}->n; ${ii}++) {')
		g.b.writeln('    cxs* it_ = (cxs*)(uintptr_t)${ts}->d[${ii}]; const uint8_t* ls_ = it_->p; int64_t ll_ = it_->n;')
		g.gen_ljoin_line(k, stages, cnt, dw, tp, r, nl, cs)
		g.b.writeln('    if (done${k}) break;')
		g.b.writeln('  }')
	}
	g.lpn = lpn0
	if g.ok && opq {
		g.b.writeln('  if (off${k}) {')
		cr, ct := if isnil(offn) { g.gen_cn_host_rt(n, nty(.str)) } else { g.gen_fcomp(offn, nty(.str)) }
		if g.ok && ct.k == .str {
			g.b.writeln('  ${r} = ${cr};')
		} else {
			g.nok()
		}
		g.b.writeln('  } else')
	}
	if !g.ok {
		if native_trace {
			native_tr('cx-native: line join refused: the loop or the off arm (${g.why})')
		}
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		return false, '', none_
	}
	g.b.writeln('  if (!ar${k}) { cxs* rs_ = (cxs*)cxn_alloc(ctx, 16 + on${k}); if (!rs_) { free(ob${k}); return 1; } if (on${k}) memcpy(rs_ + 1, ob${k}, (size_t)on${k}); free(ob${k}); rs_->n = on${k}; rs_->p = (const uint8_t*)(rs_ + 1); ${r} = rs_; }')
	g.b.writeln('  else { ${r}->n = on${k}; ${r}->p = ob${k}; }')
	if cs != 0 {
		// a byte past ASCII: the verb's own call over the answer (its ASCII
		// letters already mapped, which the verb maps the same)
		vn := if cs == 1 { 'str-upper' } else { 'str-lower' }
		g.host_name(vn)
		g.b.writeln('  if ((hi${k} & 0x80) && !off${k}) {')
		uv, ut := g.gen_host_vals([r], [nty(.str)], NHost{
			kind: 'bfn'
			name: vn
			tys:  [nty(.str)]
			rt:   nty(.str)
		})
		if !g.ok || ut.k != .str {
			g.undo(sp)
			g.neff, g.ncatch = nf, nc
			return false, '', none_
		}
		g.b.writeln('  ${r} = ${uv}; }')
	}
	g.b.writeln('  }')
	if native_trace {
		native_tr('cx-native: line join as one native loop, ${stages.len} stage(s) over ${if opq { 'an opaque source' } else { 'a sequence of strings' }}')
	}
	return true, r, nty(.str)
}

// gen_ljoin_line is gen_ljoin's body for one line (its bytes ls_, its length
// ll_): the stages innermost first, then the line written out if none skipped it
fn (mut g NGen) gen_ljoin_line(k int, stages []&CN, cnt map[int]string, dw map[int]string, tp string, r string, nl string, cs int) {
	g.b.writeln('    ${nl}++; lv${k}.n = ll_; lv${k}.p = ls_; int sk${k} = 0;')
	for i := stages.len - 1; i >= 0; i-- {
		st := stages[i]
		if st.name == 'drop' {
			c := cnt[i] or {
				g.nok()
				return
			}
			g.b.writeln('    if (!sk${k} && ${c} > 0) { ${c}--; sk${k} = 1; }')
			continue
		}
		dwv := dw[i] or { '' }
		if dwv != '' {
			g.b.writeln('    if (!sk${k} && ${dwv}) {')
		} else {
			g.b.writeln('    if (!sk${k}) {')
		}
		ps := st.c.pslots[0]
		g.plit.delete(ps)
		g.write_slot(ps, nty(.str), '&lv${k}')
		h0 := g.hosts.len
		nf := g.neff
		pv, pt := g.gen(st.c.fbody)
		if !g.ok || pt.k != .bool_ || g.neff != nf || g.hosts[h0..].any(it.kind == 'eff') {
			// a predicate outside the subset, or one with an effect call: the
			// walker's chain keeps it (its order of effects is the pull's)
			if g.ok {
				g.why = 'line join: a predicate answers ${pt.key()} or calls an effect'
			}
			g.nok()
			return
		}
		if dwv != '' {
			g.b.writeln('      if (${pv}) sk${k} = 1; else ${dwv} = 0; }')
		} else {
			g.b.writeln('      if (!(${pv})) { done${k} = 1; sk${k} = 1; } }')
		}
	}
	g.b.writeln('    if (!sk${k}) {')
	g.b.writeln('      int64_t need_ = ll_ + (nk${k} ? ${tp}->n : 0);')
	g.b.writeln('      if (on${k} + need_ > oc${k}) { int64_t nc_ = oc${k} * 2; if (nc_ < on${k} + need_) nc_ = on${k} + need_; if (nc_ < 4096) nc_ = 4096;')
	g.b.writeln('        if (ar${k}) { uint8_t* nb_ = (uint8_t*)malloc((size_t)nc_); if (!nb_) return 1; if (on${k}) memcpy(nb_, ob${k}, (size_t)on${k}); ob${k} = nb_; ar${k} = 0; ${r} = 0; }')
	g.b.writeln('        else { uint8_t* nb_ = (uint8_t*)realloc(ob${k}, (size_t)nc_); if (!nb_) { free(ob${k}); return 1; } ob${k} = nb_; }')
	g.b.writeln('        oc${k} = nc_; }')
	if cs == 0 {
		g.b.writeln('      if (nk${k} && ${tp}->n) { memcpy(ob${k} + on${k}, ${tp}->p, (size_t)${tp}->n); on${k} += ${tp}->n; }')
		g.b.writeln('      if (ll_) memcpy(ob${k} + on${k}, ls_, (size_t)ll_); on${k} += ll_; nk${k}++; }')
	} else {
		// the case verb over the join (the walker's eval_join_cased): ASCII
		// letters mapped as they are copied; a byte past ASCII leaves the
		// whole answer to the verb after the loop
		lo := if cs == 1 { 'a' } else { 'A' }
		hi := if cs == 1 { 'z' } else { 'Z' }
		d := if cs == 1 { '-' } else { '+' }
		g.b.writeln('      if (nk${k} && ${tp}->n) { int64_t j_; for (j_ = 0; j_ < ${tp}->n; j_++) { uint8_t c_ = ${tp}->p[j_]; hi${k} |= c_; ob${k}[on${k} + j_] = (c_ >= \'${lo}\' && c_ <= \'${hi}\') ? (uint8_t)(c_ ${d} 32) : c_; } on${k} += ${tp}->n; }')
		g.b.writeln('      { int64_t j_; uint8_t* o_ = ob${k} + on${k}; for (j_ = 0; j_ < ll_; j_++) { uint8_t c_ = ls_[j_]; hi${k} |= c_; o_[j_] = (c_ >= \'${lo}\' && c_ <= \'${hi}\') ? (uint8_t)(c_ ${d} 32) : c_; } } on${k} += ll_; nk${k}++; }')
	}
}

// NLineBlk is one fused line join's block (gen_ljoin,
// https://github.com/cx-home/cx-private/issues/2121): the generated C reads its
// first four words — the unread bytes' address, how many of them are whole
// lines, whether the block is one item whole (1: the source's item, not split
// at newlines) and the bytes the stream holds from its reader on (-1: unknown)
// — at offsets 0, 8, 16 and 24. Made at the loop's first host call and passed
// back on each later one, so two joins (or two workers) never share one.
struct NLineBlk {
mut:
	p   voidptr
	n   i64
	one i64
	rem i64
	// mode: 1 the handle's own blocks (io_line_block), 2 one item a pull
	// through the walker's iteration (any other source)
	mode int
	hid  int
	src  cx.Node
	idx  i64
	item string
	buf  []u8
	nblk i64
	// ended: the source's end was read (its walk noted, a handle closed)
	ended bool
	// want / lazy: the block's size and allocation (native_lblk_cfg, P4)
	want int = native_line_block
	lazy bool
}

// native_line_join_on: CX_NATIVE_LINE_JOIN=0 is the off arm of the fused line
// join (gen_ljoin): its first host call answers 0 and the generated C runs the
// compiled tree's own join over the walker's lazy chain instead — read at the
// site, so one built executable gives both arms
__global native_line_join_off = -1

const native_line_block = 1048576

// native_line_block_floor: the line join's block (the default since
// https://github.com/cx-home/cx-private/issues/2121 P5; P4 built it behind
// CX_NATIVE_RSS_FLOOR=1, M2): 128 KB of whole lines a host call — eight times
// the host calls of the 1 MB block, a block resident for the join's whole read
// instead of 1 MB of it. box-p read the block's size under the lazy block
// (d2121/p4lad.rc, 9 rounds): the wall is the same from 128 KB to 1 MB at both
// sizes, the peak least at 128 KB
const native_line_block_floor = 131072

// g_native_lblk_size / g_native_lblk_lazy: the fused line join's block as the
// switches set it (https://github.com/cx-home/cx-private/issues/2121 P4 built
// them default off; P5 makes the floor the default — read once at the first
// join, so one built executable gives every arm):
//   default: the lazy block of native_line_block_floor bytes — never larger
//     than the bytes the file holds past the reader (io_line_block_rem; a
//     pipe's stays the full block), and allocated uninitialized, so its
//     untouched pages stay off the resident set (M1: an input of a few lines
//     held a zeroed 1 MB + 64 KB block);
//   CX_NATIVE_RSS_FLOOR=0 the off arm: the 1 MB block allocated zeroed, as
//     before P4 (and the 4 MB read-back piece, native_str_back_pc);
//   CX_NATIVE_LINE_BLOCK=<bytes> (4096 or more) the block's size;
//   CX_NATIVE_LBLK_LAZY=0 / =1 the lazy block off / on, whatever the floor says.
__global (
	g_native_lblk_size = -1
	g_native_lblk_lazy = -1
)

// native_lblk_buf: N bytes for the line join's block — zeroed as before, or
// under LAZY uninitialized (vgc's malloc_noscan zero-fills, its memset making
// every page of the block resident before the first read)
fn native_lblk_buf(n int, lazy bool) []u8 {
	if lazy {
		mut p := &u8(unsafe { nil })
		$if vgc ? {
			p = &u8(C.builtin__vgc_malloc_noscan_opts(usize(n), false))
		} $else {
			p = unsafe { malloc_noscan(isize(n)) }
		}
		if !isnil(p) {
			return unsafe { p.vbytes(n) }
		}
	}
	return []u8{len: n}
}

// native_lblk_cfg reads the line join's block switches once (a race of two
// workers at their first join writes the same answer twice)
fn native_lblk_cfg() (int, bool) {
	if g_native_lblk_size < 0 {
		floor := os.getenv('CX_NATIVE_RSS_FLOOR') != '0'
		lz := os.getenv('CX_NATIVE_LBLK_LAZY')
		g_native_lblk_lazy = if lz == '1' || (floor && lz != '0') { 1 } else { 0 }
		bs := os.getenv('CX_NATIVE_LINE_BLOCK').int()
		g_native_lblk_size = if bs >= 4096 {
			bs
		} else if floor {
			native_line_block_floor
		} else {
			native_line_block
		}
	}
	return g_native_lblk_size, g_native_lblk_lazy == 1
}


// native_lblk_host answers gen_ljoin's 'lblk' site: KNODES are the source, the
// block (0 at the first call), the bytes the loop pulled off the last block,
// the phase (0 first, 1 next, 2 the last call: the loop stopped) and the lines
// pulled in all. Answers the block's address as an int (0: the off arm).
@[noinline]
fn native_lblk_host(knodes []cx.Node, envp &MatchEnv) ?cx.Node {
	if knodes.len != 5 || isnil(envp) {
		return none
	}
	bp := scalar_int(knodes[1]) or { return none }
	used := scalar_int(knodes[2]) or { return none }
	ph := scalar_int(knodes[3]) or { return none }
	nl := scalar_int(knodes[4]) or { return none }
	mut b := unsafe { &NLineBlk(nil) }
	if ph == 0 {
		if native_line_join_off < 0 {
			native_line_join_off = if os.getenv('CX_NATIVE_LINE_JOIN') == '0' { 1 } else { 0 }
		}
		if native_line_join_off == 1 {
			if native_trace {
				native_tr('cx-native: line join off (CX_NATIVE_LINE_JOIN=0): the walker chain')
			}
			return cx.mk_int(0)
		}
		b = &NLineBlk{
			rem:  -1
			mode: 2
			hid:  -1
			src:  knodes[0]
		}
		src := knodes[0]
		if src.is_iterator_node() {
			it := src.iterator_node()
			if it.source_kind == .iter_host_pull && it.source_args.len >= 3
				&& scalar_text_of(it.source_args[0]) == host_pull_io_line && it.consumed == 0
				&& !it.exhausted && it.memo.len == 0 && it.memo_base == 0 {
				id := int(scalar_int(it.source_args[2]) or { -1 })
				if id >= 0 {
					if io_line_block_ok(id) {
						bsz, lazy := native_lblk_cfg()
						b.mode = 1
						b.hid = id
						b.rem = io_line_block_rem(id)
						b.want = bsz
						if lazy && b.rem >= 0 && b.rem < i64(bsz) {
							b.want = int(if b.rem < 1 { i64(1) } else { b.rem })
						}
						b.lazy = lazy
						b.buf = native_lblk_buf(b.want + io_read_ahead_chunk, lazy)
						if native_trace && (lazy || bsz != native_line_block) {
							native_tr('cx-native: line join block ${b.want} B${if lazy { ', lazy' } else { '' }} (CX_NATIVE_LINE_BLOCK / CX_NATIVE_LBLK_LAZY / CX_NATIVE_RSS_FLOOR)')
						}
					}
				}
			}
		}
	} else {
		if bp == 0 {
			return none
		}
		b = unsafe { &NLineBlk(voidptr(bp)) }
	}
	if ph == 2 && b.ended {
		return cx.mk_int(i64(voidptr(b)))
	}
	if b.mode == 1 {
		if ph == 2 {
			if !io_line_block_take(b.hid, used) {
				return none
			}
			native_lblk_walked(mut b, nl, false)
			return cx.mk_int(i64(voidptr(b)))
		}
		p, n, eof := io_line_block(b.hid, if ph == 0 { i64(0) } else { used }, b.want, mut
			b.buf, b.lazy) or { return none }
		b.p = p
		b.n = n
		b.nblk++
		if eof && n == 0 {
			native_lblk_walked(mut b, nl, true)
		}
		return cx.mk_int(i64(voidptr(b)))
	}
	// any other source: one item a pull, read as the walker's own iteration
	// reads it (the 'onext' site's read), each a string or the run bails
	if ph == 2 {
		native_lblk_walked(mut b, nl, false)
		return cx.mk_int(i64(voidptr(b)))
	}
	if native_lift_foreign() {
		return none
	}
	mut penv := unsafe { *envp }
	og := C.cx_crun_guard()
	crun_lift_unlogged()
	item, end := iter_read_or_end(b.src, b.idx, mut penv) or {
		C.cx_crun_set_guard(og)
		return none
	}
	C.cx_crun_set_guard(og)
	b.nblk++
	if end {
		b.p = unsafe { nil }
		b.n = 0
		native_lblk_walked(mut b, nl, true)
		return cx.mk_int(i64(voidptr(b)))
	}
	if !item.is_scalar_node() || !item.scalar_value().is_string() {
		return none
	}
	b.idx++
	b.item = scalar_text_of(item)
	b.p = voidptr(b.item.str)
	b.n = i64(b.item.len)
	b.one = 1
	return cx.mk_int(i64(voidptr(b)))
}

// native_lblk_walked: the fused line join's loop is over — NL lines pulled,
// END when the source ended. A line iterator read through the handle's blocks
// is left as the walker's pulls leave it: NL items consumed, exhausted (its
// handle closed) at the end, else stopped past the line its take-while refused
// (as the fused [?for]'s bounded range leaves it: fused_for)
fn native_lblk_walked(mut b NLineBlk, nl i64, end bool) {
	b.ended = end
	if native_trace {
		native_tr('cx-native: line join, ${nl} line(s) in ${b.nblk} block(s)${if b.mode == 1 { ' of the handle' } else { ', one item a pull' }}${if end { ', to the end' } else { '' }}')
	}
	if b.mode != 1 {
		return
	}
	mut hit := unsafe { &cx.IteratorNode(b.src.iterator_node()) }
	hit.consumed = nl
	if end {
		columnar_reader_walked(mut hit)
		io_line_block_end(b.hid)
	} else {
		hit.memo_base = hit.consumed
	}
}

// gen_to_seq_copy is exec_to_seq of a native collection: [?to-array E] of any,
// [?to-sequence E] of a sequence (the compiled tree bails on an array there,
// and so the walker answers it), its items copied into a new native array or
// sequence. Anything else (an iterator, a record, an opaque value) is refused
// here, and the node stays the compiled tree's host site.
fn (mut g NGen) gen_to_seq_copy(n &CN) (string, &NTy) {
	arr := n.name == 'array'
	sv, st := g.gen(n.kids[0])
	if !g.ok || st.k != .arr || isnil(st.elem) || st.elem.k == .never || (!arr && st.array) {
		return g.fail()
	}
	ts := g.t(st)
	g.b.writeln('  ${ts} = ${sv};')
	rt := &NTy{
		k:     .arr
		keys:  st.keys
		fts:   st.fts
		elem:  st.elem
		array: arr
		mark:  if arr { arr_marker_name } else { seq_marker_name }
	}
	r := g.t(rt)
	g.b.writeln('  ${r} = cxn_arr(ctx, ${ts}->n); if (!${r}) return 1;')
	g.b.writeln('  { int64_t k_; for (k_ = 0; k_ < ${ts}->n; k_++) ${r}->d[k_] = ${ts}->d[k_]; ${r}->n = ${ts}->n; }')
	return r, rt
}

// g_native_gen_opq: native_gen_q's second try of a unit with an effect call is
// running (cx-private#2047) — generation runs under g_native_mu, one at a time
__global g_native_gen_opq = false

// g_native_gen_nokleave: native_gen_q's third try of a unit refused only for an
// operator answer read in an int kind beside an opaque operand (NHost.kleave)
// whose opaque-read generation does not compile: the operator read in its int
// kind as before cx-private#2047's q22 fix (fasta's [* $line.seed 3877]) — in
// this generation's own opaque-read retry too (an operator answer read opaque
// there makes fasta's [$range 0 [- $n 1] 60] a compiled-tree node).
// Under g_native_mu, as g_native_gen_opq.
__global g_native_gen_nokleave = false

// g_native_gen_nohost: native_gen_q's try of a unit with an effect call whose
// [par] map's par_map fallback was a compiled-tree site beside the effect
// (cx-private#2055) is running — every [par] map gen_map_loop_or_par takes
// runs the native parallel loop with the serial native loop as its only
// fallback, the shape a map whose body makes an effect call takes
// (cx-private#1934: binary-trees' main inlined into its top-level form beside
// io:write-file). Under g_native_mu, as g_native_gen_opq.
__global g_native_gen_nohost = false

// g_native_gen_noljinl: a unit refused for an effect site beside a site that
// may leave the run, whose effect sites include a line join inlined from a
// callee (NGen.ljinl), is generated once more with no line join inside an
// inline: the callee is called as before (through the evaluator), its own unit
// the loop's (https://github.com/cx-home/cx-private/issues/2121: k-nucleotide's
// main-lines beside its [par] reports' compiled-tree map). Under g_native_mu.
__global g_native_gen_noljinl = false

// g_native_gen_okf: the tries' switches in force when native_gen_q's last
// generation was answered (1 g_native_gen_opq, 2 g_native_gen_nohost, 4
// g_native_gen_nokleave). The training run writes them in the unit's record
// (G<n>;), and a lazy site's fill generates the unit again with them set
// (native_lazy_gen), so it runs the one try that answered, not every try
// before it (cx-core-code#268: regex-redux' top-level form was generated three
// times at the first ask of its [par] site, binary-trees' twice). Under
// g_native_mu, as g_native_gen_opq.
__global g_native_gen_okf = 0

// NZipSrc is one source of a native zip: a collection (C cxa*), the items it
// skips (a [?drop]'s count) and the most it gives (a [?take]'s; -1: all)
struct NZipSrc {
	arr  string
	elem &NTy = unsafe { nil }
	off  string
	lim  string
}

// gen_zip_seq is [?to-sequence [?zip S1 … Sk]] (cx-private#2047, census item
// L): each source a native collection — a [?scan] materialized (gen_scan_arr),
// under a [?drop N] or [?take N], or any expression of a native collection
// shape — and the answer a collection of k-item tuples, the i-th the sources'
// i-th items, as many as the shortest source gives (the walker's n-ary
// stepper). The item shapes must not all be one (a tuple's rule: a row of one
// shape is a sequence, left to the compiled tree).
fn (mut g NGen) gen_zip_seq(n &CN) (string, &NTy) {
	z := n.kids[0]
	if z.kids.len < 2 || z.kids.len > 8 {
		return g.fail()
	}
	mut srcs := []NZipSrc{}
	for k in z.kids {
		srcs << g.gen_zip_src(k) or { return g.fail() }
	}
	mut fts := []&NTy{}
	mut all_same := true
	for zs in srcs {
		if !(zs.elem.scalar() || zs.elem.k == .str) {
			g.why = 'zip over ${zs.elem.k} items'
			return g.fail()
		}
		if fts.len > 0 && !ty_eq(fts[0], zs.elem) {
			all_same = false
		}
		fts << zs.elem
	}
	if all_same {
		g.why = 'zip over items of one shape'
		return g.fail()
	}
	tt := &NTy{
		k:   .tup
		fts: fts
	}
	rt := &NTy{
		k:     .arr
		elem:  tt
		array: n.name == 'array'
		mark:  if n.name == 'array' { arr_marker_name } else { '' }
	}
	m := g.t(nty(.i64_))
	g.b.writeln('  ${m} = INT64_MAX;')
	for zs in srcs {
		g.b.writeln('  { int64_t zl_ = ${zs.arr}->n - ${zs.off}; if (zl_ < 0) zl_ = 0; if (${zs.lim} >= 0 && zl_ > ${zs.lim}) zl_ = ${zs.lim}; if (zl_ < ${m}) ${m} = zl_; }')
	}
	r := g.t(rt)
	ii := g.t(nty(.i64_))
	g.b.writeln('  ${r} = cxn_arr(ctx, ${m}); if (!${r}) return 1;')
	g.b.writeln('  for (${ii} = 0; ${ii} < ${m}; ${ii}++) {')
	g.b.writeln('    uint64_t* zt_ = (uint64_t*)cxn_alloc(ctx, ${8 * srcs.len}); if (!zt_) return 1;')
	for j, zs in srcs {
		g.b.writeln('    zt_[${j}] = ${zs.arr}->d[${zs.off} + ${ii}];')
	}
	g.b.writeln('    ${r}->d[${ii}] = (uint64_t)(uintptr_t)zt_;')
	g.b.writeln('  }')
	g.b.writeln('  ${r}->n = ${m};')
	return r, rt
}

fn (mut g NGen) gen_zip_src(k &CN) ?NZipSrc {
	if k.k == .iter_ && k.name in ['drop', 'take'] && k.kids.len == 2 {
		cv, ct := g.gen(k.kids[0])
		if !g.ok || ct.k != .i64_ {
			return none
		}
		inner := g.gen_zip_src(k.kids[1])?
		c := g.t(nty(.i64_))
		g.b.writeln('  ${c} = ${cv}; if (${c} < 0) return 1;')
		if k.name == 'drop' {
			if inner.lim != '-1' {
				return none
			}
			o := g.t(nty(.i64_))
			g.b.writeln('  ${o} = ${inner.off} + ${c};')
			return NZipSrc{
				arr:  inner.arr
				elem: inner.elem
				off:  o
				lim:  '-1'
			}
		}
		if inner.lim != '-1' {
			return none
		}
		return NZipSrc{
			arr:  inner.arr
			elem: inner.elem
			off:  inner.off
			lim:  c
		}
	}
	if k.k == .scan_seq {
		a, et := g.gen_scan_arr(k)?
		return NZipSrc{
			arr:  a
			elem: et
			off:  '0'
			lim:  '-1'
		}
	}
	v, t := g.gen(k)
	if !g.ok || t.k != .arr || isnil(t.elem) {
		return none
	}
	a := g.t(t)
	g.b.writeln('  ${a} = ${v};')
	return NZipSrc{
		arr:  a
		elem: t.elem
		off:  '0'
		lim:  '-1'
	}
}

// gen_scan_arr materializes a [?scan SRC [using [?fn ($a $x) STEP]] [init I]]
// (the compiled tree's scan_seq, exec_scan_seq): the seed, then one step per
// item of a native collection SRC; the step's shape must be the seed's
fn (mut g NGen) gen_scan_arr(n &CN) ?(string, &NTy) {
	if n.kids.len != 3 || n.slots.len != 2 {
		return none
	}
	sv, st := g.gen(n.kids[0])
	if !g.ok || st.k != .arr || isnil(st.elem) {
		return none
	}
	iv, it := g.gen(n.kids[1])
	if !g.ok || !(it.scalar() || it.k == .str) {
		return none
	}
	src := g.t(st)
	acc := g.t(it)
	out := g.t(&NTy{
		k:    .arr
		elem: it
	})
	ii := g.t(nty(.i64_))
	g.b.writeln('  ${src} = ${sv};')
	g.b.writeln('  ${acc} = ${iv};')
	g.b.writeln('  ${out} = cxn_arr(ctx, ${src}->n + 1); if (!${out}) return 1;')
	g.b.writeln('  ${out}->d[0] = ${enc(acc, it)};')
	g.b.writeln('  for (${ii} = 0; ${ii} < ${src}->n; ${ii}++) {')
	g.b.writeln(sig_poll('${ii}'))
	g.write_slot(n.slots[0], it, acc)
	g.write_slot(n.slots[1], st.elem, dec('${src}->d[${ii}]', st.elem))
	bv, bt := g.gen(n.kids[2])
	if !g.ok || !ty_eq(bt, it) {
		return none
	}
	g.b.writeln('  ${acc} = ${bv};')
	g.b.writeln('  ${out}->d[${ii} + 1] = ${enc(acc, it)};')
	g.b.writeln('  }')
	g.b.writeln('  ${out}->n = ${src}->n + 1;')
	return out, it
}

// NSnap is what an abandoned try at a node's native code undoes (NGen.snap /
// undo): the code and the call sites, free names, self calls and owned reads
// it added. Temporaries and file-scope helpers it declared stay, unused.
struct NSnap {
	blen      int
	hosts     int
	pgs       int
	pgu       int
	pgp       map[int]int
	hnames    int
	frees     int
	ftys      int
	fslot     map[string]int
	selfs     int
	owned     int
	own_reads int
	own_ok    int
	why       string
	st        map[int]&NTy
	kops      int
}

fn (mut g NGen) snap() NSnap {
	return NSnap{
		blen:      g.b.len
		hosts:     g.hosts.len
		pgs:       g.pgs.len
		pgu:       g.pgu.len
		pgp:       g.pgp.clone()
		hnames:    g.hnames.len
		frees:     g.frees.len
		ftys:      g.ftys.len
		fslot:     g.fslot.clone()
		selfs:     g.selfs
		owned:     g.owned.len
		own_reads: g.own_reads
		own_ok:    g.own_ok
		why:       g.why
		st:        g.st.clone()
		kops:      g.kops
	}
}

fn (mut g NGen) undo(s NSnap) {
	g.b.go_back_to(s.blen)
	g.hosts.trim(s.hosts)
	g.pgs.trim(s.pgs)
	g.pgu.trim(s.pgu)
	g.pgp = s.pgp.clone()
	g.hnames.trim(s.hnames)
	g.frees.trim(s.frees)
	g.ftys.trim(s.ftys)
	g.fslot = s.fslot.clone()
	g.selfs = s.selfs
	g.owned.trim(s.owned)
	g.own_reads = s.own_reads
	g.own_ok = s.own_ok
	g.why = s.why
	g.st = s.st.clone()
	g.kops = s.kops
	g.sink = unsafe { nil }
	g.fsink = unsafe { nil }
	g.csink = unsafe { nil }
	g.sunk = false
	g.ok = true
}

// gen_cn_host runs a compiled-tree node the native subset has no arm for — a
// [?fn] value, a local closure's call, a [?map] serial or [par], a [?zip] /
// [?take] / [?drop] / [?chunks] value, a [?to-sequence] (cx-private#2000,
// DIVERGE-1: the whole function was refused at iter_ / to_seq) — through
// ctx->hcall: the compiled tree evaluates the node over the slots and free
// names it reads, the answer opaque. A node that leaves its loop (a break or
// continue), or one that builds a closure in a function with captures or a
// walker-hosted one (whose names the closure would capture from a frame the
// call does not carry), stays refused.
// native_map_par_min is the source length above which a [?to-array] of a
// [par] map whose body loops runs the evaluator's par_map (up to four
// workers) instead of the serial native loop (cx-private#1934, box-p-snpm,
// spectral-norm with the sum fold: the serial loop 125.4 ms at N=2000,
// 277.8 at 3000 and 479.6 at 4000, against the par_map's 316.0 at 4000;
// the crossover sits near 2000). CX_NATIVE_MAP_PAR_MIN sets it.
const native_map_par_min = native_env_i64('CX_NATIVE_MAP_PAR_MIN', 2000)

// native_par_loop_on: CX_NATIVE_PAR_LOOP=0 keeps a [par] map above the bound
// on the evaluator's par_map (the A/B of gen_par_native, and the path its
// fallback takes)
const native_par_loop_on = os.getenv('CX_NATIVE_PAR_LOOP') != '0'

// native_par_bytes_on: a [par] map whose items are opaque values (a row's
// packed bytes) runs as the native parallel loop, each worker answering its
// own opaque list's indexes and the caller taking the values at the join
// (https://github.com/cx-home/cx-private/issues/2119). CX_NATIVE_PAR_BYTES=0:
// off — refused at generation, and a built worker of such a site answers 1 at
// run time, so the serial native loop runs as before.
const native_par_bytes_on = os.getenv('CX_NATIVE_PAR_BYTES') != '0'

fn native_env_i64(name string, d i64) i64 {
	s := os.getenv(name)
	if s == '' || s.i64() < 0 {
		return d
	}
	return s.i64()
}

// cn_fn_val_stays: H is a 'cn' site of a [?fn] value (an iter_ fn_val) that
// exec_fn_val always answers there — the site's run is never hosted and has
// the def's scope, the lambda's body compiles over that scope
// (compiled_lambda_for, as lambda_closure compiles it), it reads no module
// member (a cx-stdlib/cx member, which reads the whole frame, bails), and the
// process does not snapshot every [?fn]'s frame (CX_FN_CAPTURE_ALL, read once)
// — so the site leaves the run on nothing, and an effect call beside it keeps
// the unit native (cx-private#2048, family J; the rule of cx-private#2055)
fn cn_fn_val_stays(h NHost) bool {
	if h.kind != 'cn' || isnil(h.cn) || isnil(h.ds) || h.cn.k != .iter_ || h.cn.name != 'fn_val'
		|| h.cn.c.asts.len != 1 || fn_capture_all_default() {
		return false
	}
	a := h.cn.c.asts[0]
	if a !is cx.ProgramDirective {
		return false
	}
	fd := a as cx.ProgramDirective
	params, body := extract_params_and_body(fd) or { return false }
	cd := compiled_lambda_for(fd, params, body, h.ds)
	if isnil(cd) {
		return false
	}
	for raw in cd.refs {
		if raw.contains(':') {
			return false
		}
	}
	return true
}

// cn_desc names a 'cn' host site's node for the strict fell-back line
// (cx-private#2046: the --native-only list of the ten programs names the
// form each stops at): its kind and name — the builtin of a call_b, the
// directive of an iter_ — and, for a fold or a comprehension the compiled
// tree runs because its source has no native shape, that source's node.
fn cn_desc(n &CN) string {
	if isnil(n) {
		return '?'
	}
	mut d := '${n.k}'
	if n.name != '' {
		d += ' ${n.name}'
	}
	if n.k in [.reduce, .for_] && n.kids.len > 0 && !isnil(n.kids[0]) {
		k0 := n.kids[0]
		d += ' over ${k0.k}'
		if k0.name != '' {
			d += ' ${k0.name}'
		}
	}
	return d
}

// cn_empty_arr_lit: node N is the literal `[]`, an array with no items
fn cn_empty_arr_lit(n &CN) bool {
	if isnil(n) || n.k != .lit {
		return false
	}
	// cx-examples#249: the evaluator builds the literal `[]` as the compact array
	// value (a cx.ArrayNode with no items); the marker Element is its older shape
	if n.v.is_array_node() {
		return n.v.array_items().len == 0
	}
	return n.v.is_element() && n.v.element_head().name == arr_marker_name
		&& n.v.element().items.len == 0 && n.v.element().attrs.len == 0
}

// cn_has_loop: node N or a node below it loops (a comprehension, a loop, a
// fold or a sequence step) — a map body whose cost grows with its input
fn cn_has_loop(n &CN) bool {
	if isnil(n) {
		return false
	}
	if !isnil(n.fr) || n.k in [.for_, .loop_, .reduce, .iter_, .scan_seq] {
		return true
	}
	for k in n.kids {
		if cn_has_loop(k) {
			return true
		}
	}
	return false
}

// cn_calls_loop_def: node N calls a def (call_d) whose compiled body loops
// (cn_has_loop) or that recurses — directly, or through the defs it calls, to
// depth 4 — read from the defining scope as gen_call_d reads the callee
// (https://github.com/cx-home/cx-private/issues/2052)
fn (g &NGen) cn_calls_loop_def(n &CN, depth int, seen []string) bool {
	if isnil(n) || isnil(g.ds) || depth > 4 {
		return false
	}
	if n.k == .call_d && n.c.keys.len == 0 {
		if n.name in seen {
			return true
		}
		clp := scope_closure_ptr(g.ds, n.name)
		if !isnil(clp) && clp.captured_len() == 0 {
			cd := clp.compiled()
			if !isnil(cd) && !isnil(cd.root) {
				if cn_has_loop(cd.root) {
					return true
				}
				mut s2 := seen.clone()
				s2 << n.name
				if g.cn_calls_loop_def(cd.root, depth + 1, s2) {
					return true
				}
			}
		}
	}
	for k in n.kids {
		if g.cn_calls_loop_def(k, depth, seen) {
			return true
		}
	}
	return false
}

// cn_pure_len: node N reads only literals, slots, free names, operators and
// $count over them, so generating it twice answers the same with no effect
fn cn_pure_len(n &CN) bool {
	if isnil(n) {
		return false
	}
	return match n.k {
		.lit, .local, .free { true }
		.op { n.kids.all(cn_pure_len(it)) }
		.call_b { n.name == 'count' && n.kids.all(cn_pure_len(it)) }
		else { false }
	}
}

// gen_map_loop_or_par is N = [?to-array MN] for MN a [par] map whose body
// loops, over an int [$range LO HI] or a slot's array (or a free name's, for
// a body that calls a def through the evaluator): the source's length
// first, then the serial native loop (gen_for of MN.fr) at or below
// native_map_par_min items and, above it, the native parallel loop
// (gen_par_native) where the body takes one, the compiled tree's par_map as
// its fallback, its answer read back as the loop's shape. A source or body of another shape
// fails, and the caller undoes the try.
// BARE: N is the [par] map itself, not a [?to-array] of it — the compiled
// tree's host answers its iterator, not the items, so the serial native loop
// is the parallel loop's only fallback.
fn (mut g NGen) gen_map_loop_or_par(n &CN, mn &CN, bare bool) (string, &NTy) {
	f := mn.fr
	// a body that loops, or one that makes an effect call (its items are
	// worth a thread each: cx-private#2046 family C)
	// MN's kids: the source alone ([using [?fn …]]), or the source and a
	// partial's fixed arguments ([using [\$f A _]], CN.kinds one per
	// argument): F's yield reads those arguments itself, by name
	// (map_partial_as_for) — binary-trees' [\$depth-line \$deepest _] and
	// mandelbrot's [\$row \$size _] were refused here and ran as the serial
	// native loop (https://github.com/cx-home/cx-private/issues/2052)
	if isnil(f) || mn.kids.len == 0 || (mn.kids.len != 1
		&& mn.c.kinds.len != mn.kids.len - 1 + mn.c.kinds.filter(it == 'hole').len) {
		return g.fail()
	}
	lp := cn_has_loop(f.yield) || g.cn_has_eff(f.yield)
	// a body that calls a def the evaluator answers (a host site per item:
	// regex-redux's [$re:find-all], cx-private#2085) is worth a thread an
	// item too, and runs on the workers from two items, as the walker's
	// par_map runs any [par] map of two or more
	hd := !lp && g.par_body_has_dcall(f)
	// a body that calls a def whose own body loops or recurses — inlined as
	// native code, so neither a loop in the body's nodes nor a host site —
	// is worth a thread an item too, from two items (binary-trees' depth
	// lines, mandelbrot's rows, fannkuch-redux's rotations ran as the serial
	// native loop: https://github.com/cx-home/cx-private/issues/2052)
	ld := !lp && !hd && g.cn_calls_loop_def(f.yield, 0, []string{})
	if !lp && !hd && !ld {
		return g.fail()
	}
	pmin := if hd || ld { i64(1) } else { native_map_par_min }
	sk := mn.kids[0]
	big := g.t(nty(.i64_))
	// the native parallel loop's source: LO of an int range, or the array
	mut pbase := ''
	mut psrc := ''
	mut pts := nty(.never)
	mut pcnt := ''
	if sk.k == .call_b && sk.name == 'range' && sk.kids.len == 2 && !n_shadowed(g.ds, 'range')
		&& cn_pure_len(sk.kids[0]) && cn_pure_len(sk.kids[1])
		&& (!sk.kids.any(it.k == .call_b) || !n_shadowed(g.ds, 'count')) {
		lo, tl := g.gen(sk.kids[0])
		hi, th := g.gen(sk.kids[1])
		if !g.ok || tl.k != .i64_ || th.k != .i64_ || tl.errv || th.errv {
			return g.fail()
		}
		lv := g.t(nty(.i64_))
		hv := g.t(nty(.i64_))
		g.b.writeln('  ${lv} = ${lo}; ${hv} = ${hi};')
		// HI - LO + 1 > MIN without overflow
		g.b.writeln('  ${big} = ${hv} >= ${lv} && (uint64_t)${hv} - (uint64_t)${lv} >= (uint64_t)${pmin}LL;')
		pbase = lv
		pcnt = '(${hv} - ${lv} + 1)'
	} else if sk.k == .local || (hd && sk.k == .free) || (sk.k == .call_b && sk.name == 'range'
		&& sk.kids.len == 3 && !n_shadowed(g.ds, 'range') && sk.kids.all(cn_pure_len(it))
		&& (!sk.kids.any(it.k == .call_b) || !n_shadowed(g.ds, 'count'))) {
		// a slot's array; for a body that calls a def, a free name's too
		// (regex-redux's [?const] variants, read by main as a free name); a
		// stepped int [$range LO HI STEP] as the int sequence the native
		// range builds, its items handed to the workers as an array's are
		// (binary-trees' depths [$range 4 $n 2] ran as the serial native
		// loop: https://github.com/cx-home/cx-private/issues/2052)
		sv, ts := g.gen(sk)
		if !g.ok || ts.k != .arr || ts.errv {
			return g.fail()
		}
		ps := g.t(ts)
		g.b.writeln('  ${ps} = ${sv};')
		g.b.writeln('  ${big} = (${ps})->n > ${pmin}LL;')
		psrc = ps
		pts = ts
		pcnt = '(${ps})->n'
	} else if sk.k in [.seq, .arr] && native_par_lit_on && cn_par_lit_pure(sk) {
		// a literal source (cx-private#2121: k-nucleotide's seven reports
		// over (1, 2, [?splice \$wanted]) ran as the serial native loop): a
		// literal of one native shape is the array the workers share; one of
		// several shapes is its segments (gen_par_segs), each run by the loop
		// with the item's slot of that segment's shape. Its items are
		// literals, slots and free names, read again by the serial loop.
		sn := g.snap()
		sv, ts := g.gen(sk)
		if g.ok && ts.k == .arr && !ts.errv && !isnil(ts.elem) && ts.elem.k != .never
			&& !ty_has_opq(ts.elem) {
			ps := g.t(ts)
			g.b.writeln('  ${ps} = ${sv};')
			g.b.writeln('  ${big} = (${ps})->n > ${pmin}LL;')
			psrc = ps
			pts = ts
			pcnt = '(${ps})->n'
		} else {
			g.undo(sn)
			segv, segt := g.gen_par_segs(sk) or { return g.fail() }
			return g.gen_map_par_segs(n, f, segv, segt, pmin, big, bare)
		}
	} else {
		return g.fail()
	}
	st0 := g.st.clone()
	peff := g.cn_hostable(n) && (g.cn_has_eff(n) || g.par_body_has_eff(f))
	g.st = st0.clone()
	if !g.cn_hostable(n) || peff || bare || g_native_gen_nohost {
		// a body the compiled tree cannot host (a map inlined into a
		// walker-hosted body: its closure is built under the form's names)
		// has no par_map fallback: the map was refused as a [par] loop there
		// and ran the serial native loop at every N. Above the bound it runs
		// the native parallel loop, the serial native loop (generated once,
		// so a run below the bound generates no more than before) where the
		// worker is not taken. A body that makes an effect call takes the
		// same shape (cx-private#2055 on family C): a par_map fallback is a
		// compiled-tree site beside an effect call, which may leave the run
		// after an effect acted, so the unit was refused whole; the workers
		// answer 1 only when no effect acted on any share
		// (native_par_settle), so the serial native loop runs every item's
		// effect once, and 2 (an effect acted, then a share failed) stops
		// the run as before
		b0 := g.b.len
		v, t := g.gen_for(f)
		if !g.ok || t.k == .never || t.errv {
			return g.fail()
		}
		r := g.t(t)
		g.b.writeln('  ${r} = ${v};')
		ser := g.b.after(b0)
		g.b.go_back_to(b0)
		g.st = st0.clone()
		okd := g.t(nty(.bool_))
		g.b.writeln('  ${okd} = 0; if (${big}) {')
		pok := g.gen_par_native(f, pbase, psrc, pts, pcnt, t, r) or { '' }
		if pok == '' {
			return g.fail()
		}
		g.b.writeln('  ${okd} = ${pok}; }')
		g.st = st0.clone()
		g.b.writeln('  if (!${okd}) {')
		g.b.write_string(ser)
		g.b.writeln('  }')
		if native_trace {
			native_tr('cx-native: [par] map: the serial native loop is its fallback (no host)')
		}
		return r, t
	}
	g.b.writeln('  if (!${big}) {')
	v, t := g.gen_for(f)
	if !g.ok || t.k == .never || t.errv {
		return g.fail()
	}
	r := g.t(t)
	g.b.writeln('  ${r} = ${v};')
	g.b.writeln('  } else {')
	// the host reads the slots as they were before the loop wrote its own
	g.st = st0.clone()
	// above the bound the map runs as a native parallel loop when its body
	// takes one (gen_par_native); the evaluator's par_map stays as the
	// fallback, run only when the native workers did not answer
	pok := g.gen_par_native(f, pbase, psrc, pts, pcnt, t, r) or { '' }
	g.st = st0.clone()
	if pok != '' {
		g.b.writeln('  if (!${pok}) {')
	}
	hv, ht := g.gen_cn_host_rt(n, t)
	if !g.ok || !ty_eq(ht, t) {
		return g.fail()
	}
	g.parfb << voidptr(n)
	g.b.writeln('  ${r} = ${hv};')
	if pok != '' {
		g.b.writeln('  }')
	}
	g.b.writeln('  }')
	g.st = st0.clone()
	return r, t
}

// native_count_sink_on: CX_NATIVE_COUNT_SINK=0 keeps a [\$count [?for …]]'s
// items, counted after (the A/B of cx-private#2121 S3)
const native_count_sink_on = os.getenv('CX_NATIVE_COUNT_SINK') != '0'

// count_sink_yield: the yield Y of a counted comprehension is a slot holding a
// native value that is never an err nor opaque (so never the empty sequence
// the compiled tree's for_step drops): each yield counts one
fn (g &NGen) count_sink_yield(y &CN) bool {
	if isnil(y) || y.k != .local {
		return false
	}
	t := g.sty(y.slot) or { return false }
	return t.k !in [.never, .opq] && !t.errv && !t.merr && !ty_has_opq(t)
}

// native_par_lit_on: CX_NATIVE_PAR_LIT=0 keeps a [par] map over a literal
// source as the serial native loop (the A/B of cx-private#2121's segments)
const native_par_lit_on = os.getenv('CX_NATIVE_PAR_LIT') != '0'

// cn_par_lit_pure: N is a `(…)` / `[…]` literal whose items (plain or
// [?splice]d) are literals, slots or free names — read twice (the workers'
// source, then the serial loop's where the workers are not taken) with the
// same answer and no effect
fn cn_par_lit_pure(n &CN) bool {
	if isnil(n) || n.kids.len == 0 || (n.c.kinds.len > 0 && n.c.kinds.len != n.kids.len) {
		return false
	}
	for kid in n.kids {
		if isnil(kid) || kid.k !in [.lit, .local, .free] {
			return false
		}
	}
	return true
}

// gen_par_segs is SK, a literal [par] map source whose items are of several
// native shapes (k-nucleotide's (1, 2, [?splice \$wanted]): two ints and five
// strings, which the native subset builds as an opaque sequence through the
// evaluator, gen_spliced), as its segments of one shape each, in order: a run
// of plain items of one shape as a fresh array, a spliced native sequence as
// itself (an empty one adds no item). The answer: the segments' C names and
// their array shapes; none where an item is no native value or a spliced one
// no native sequence, or where the literal has one shape (the plain path).
fn (mut g NGen) gen_par_segs(sk &CN) ?([]string, []&NTy) {
	mut segv := []string{}
	mut segt := []&NTy{}
	mut run := []string{}
	mut rty := nty(.never)
	for i, kid in sk.kids {
		sp := sk.c.kinds.len > 0 && sk.c.kinds[i] == 'splice'
		v, t := g.gen(kid)
		if !g.ok || t.k == .never || t.errv {
			return none
		}
		if sp {
			if t.k != .arr || isnil(t.elem) || t.elem.k == .never || t.elem.errv
				|| ty_has_opq(t.elem) {
				return none
			}
			if run.len > 0 {
				segv << g.par_seg_run(run, rty)
				segt << par_seg_ty(rty)
				run = []string{}
				rty = nty(.never)
			}
			tv := g.t(t)
			g.b.writeln('  ${tv} = ${v};')
			segv << tv
			segt << t
			continue
		}
		if !(t.scalar() || t.k == .str || t.k == .rec) || ty_has_opq(t) {
			return none
		}
		if rty.k != .never && !ty_eq(rty, t) {
			segv << g.par_seg_run(run, rty)
			segt << par_seg_ty(rty)
			run = []string{}
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		run << enc(tv, t)
		rty = t
	}
	if run.len > 0 {
		segv << g.par_seg_run(run, rty)
		segt << par_seg_ty(rty)
	}
	if segt.len < 2 {
		return none
	}
	return segv, segt
}

// par_seg_ty: the shape of a segment of plain items of shape ET
fn par_seg_ty(et &NTy) &NTy {
	return &NTy{
		k:     .arr
		elem:  et
		array: false
		mark:  seq_marker_name
	}
}

// par_seg_run: a fresh array of the encoded values VALS of shape ET
fn (mut g NGen) par_seg_run(vals []string, et &NTy) string {
	r := g.t(par_seg_ty(et))
	g.b.writeln('  ${r} = cxn_arr(ctx, ${vals.len}); if (!${r}) return 1;')
	for i, v in vals {
		g.b.writeln('  ${r}->d[${i}] = ${v};')
	}
	g.b.writeln('  ${r}->n = ${vals.len};')
	return r
}

// gen_seg_loop: F's loop over the array SV of shape STY (a segment of a
// literal source, gen_par_segs): F with its one generator's source the slot
// of a fresh index, of that shape
fn (mut g NGen) gen_seg_loop(f &CFor, sv string, sty &NTy) (string, &NTy) {
	sa := g.nslots - g.soff
	g.b.writeln('  ${g.sv(sa, sty)} = ${sv};')
	g.set_sty(sa, sty)
	st := f.steps[0]
	f2 := &CFor{
		steps:    [
			CForStep{
				kind:  st.kind
				expr:  &CN{
					k:    .local
					slot: sa
				}
				slots: st.slots.clone()
			},
		]
		take:     f.take
		ptake:    f.ptake
		yield:    f.yield
		yform:    f.yform
		oform:    f.oform
		nbar:     f.nbar
		ast:      f.ast
		src_bind: f.src_bind
	}
	g.mapfor = voidptr(f2)
	return g.gen_for(f2)
}

// gen_segs_serial: the serial native loop of F over the segments SEGV (shapes
// SEGT) one after another, the answers in one array of CNT items in order
fn (mut g NGen) gen_segs_serial(f &CFor, segv []string, segt []&NTy, cnt string) (string, &NTy) {
	st0 := g.st.clone()
	mut parts := []string{}
	mut rt := nty(.never)
	for k, sty in segt {
		g.st = st0.clone()
		v, t := g.gen_seg_loop(f, segv[k], sty)
		if !g.ok || t.k != .arr || t.errv || isnil(t.elem) || (rt.k != .never && !ty_eq(rt, t)) {
			return g.fail()
		}
		pv := g.t(t)
		g.b.writeln('  ${pv} = ${v};')
		parts << pv
		rt = t
	}
	g.st = st0.clone()
	r := g.t(rt)
	g.b.writeln('  ${r} = cxn_arr(ctx, ${cnt}); if (!${r}) return 1; ${r}->n = 0;')
	for pv in parts {
		g.b.writeln('  memcpy(${r}->d + ${r}->n, (${pv})->d, 8 * (size_t)(${pv})->n); ${r}->n += (${pv})->n;')
	}
	return r, rt
}

// gen_map_par_segs is gen_map_loop_or_par's map N (loop F) over a literal
// source of several shapes (gen_par_segs: segments SEGV of shapes SEGT): the
// native parallel loop over the items' count above PMIN, each worker's
// share meeting the segments in turn (gen_par_segs_share), and the serial
// native loop over the segments as its fallback, never the compiled tree's
// par_map (whose source would be the opaque sequence) — cx-private#2121
fn (mut g NGen) gen_map_par_segs(n &CN, f &CFor, segv []string, segt []&NTy, pmin i64, big string, bare bool) (string, &NTy) {
	cnt := g.t(nty(.i64_))
	g.b.writeln('  ${cnt} = ${segv.map('(${it})->n').join(' + ')};')
	g.b.writeln('  ${big} = ${cnt} > ${pmin}LL;')
	src := g.t(&NTy{
		k:     .arr
		elem:  segt[0]
		array: false
		mark:  seq_marker_name
	})
	g.b.writeln('  ${src} = cxn_arr(ctx, ${segv.len}); if (!${src}) return 1; ${src}->n = ${segv.len};')
	for k, sv in segv {
		g.b.writeln('  ${src}->d[${k}] = (uint64_t)(uintptr_t)(${sv});')
	}
	st0 := g.st.clone()
	b0 := g.b.len
	v, t := g.gen_segs_serial(f, segv, segt, cnt)
	if !g.ok || t.k == .never || t.errv {
		return g.fail()
	}
	r := g.t(t)
	g.b.writeln('  ${r} = ${v};')
	ser := g.b.after(b0)
	g.b.go_back_to(b0)
	g.st = st0.clone()
	okd := g.t(nty(.bool_))
	g.b.writeln('  ${okd} = 0; if (${big}) {')
	g.psegs = segt.clone()
	pok := g.gen_par_native(f, '', src, segt[0], cnt, t, r) or { '' }
	g.psegs = []&NTy{}
	if pok == '' {
		return g.fail()
	}
	g.b.writeln('  ${okd} = ${pok}; }')
	g.st = st0.clone()
	g.b.writeln('  if (!${okd}) {')
	g.b.write_string(ser)
	g.b.writeln('  }')
	if native_trace {
		native_tr('cx-native: [par] map over a literal of ${segt.len} segments: the serial native loop is its fallback')
	}
	return r, t
}

// gen_par_segs_share: a worker's share [pw_lo, pw_hi) of site PS's literal
// source of segments (PS.segs; pw_e->src holds the segments' arrays): the
// share meets each segment in turn, F's loop generated once per segment with
// the item's slot of that segment's shape, its answers written into the
// caller's array at their own index (cx-private#2121)
fn (mut g NGen) gen_par_segs_share(ps &NParSite, f &CFor) (string, &NTy) {
	st0 := g.st.clone()
	mut rt := nty(.never)
	g.b.writeln('  { int64_t pw_go = 0;')
	for k, sty in ps.segs {
		g.st = st0.clone()
		g.b.writeln('  { cxa* pw_g = (cxa*)(uintptr_t)pw_e->src->d[${k}]; int64_t pw_ga = pw_lo > pw_go ? pw_lo : pw_go; int64_t pw_gb = pw_hi < pw_go + pw_g->n ? pw_hi : pw_go + pw_g->n;')
		g.b.writeln('  if (pw_ga < pw_gb) { cxa* pw_s = cxn_arr(ctx, pw_gb - pw_ga); if (!pw_s) return 1; memcpy(pw_s->d, pw_g->d + (pw_ga - pw_go), 8 * (size_t)(pw_gb - pw_ga)); pw_s->n = pw_gb - pw_ga;')
		wv, wt := g.gen_seg_loop(f, 'pw_s', sty)
		if !g.ok || wt.k != .arr || wt.errv || (rt.k != .never && !ty_eq(rt, wt)) {
			return g.fail()
		}
		rt = wt
		g.b.writeln('  if ((${wv})->n != pw_gb - pw_ga) return 1;')
		g.b.writeln('  memcpy(pw_e->out->d + pw_ga, (${wv})->d, 8 * (size_t)(pw_gb - pw_ga)); }')
		g.b.writeln('  pw_go += pw_g->n; }')
	}
	g.b.writeln('  }')
	g.st = st0.clone()
	return 'pw_e->out', rt
}

// par_body_has_eff: the serial loop F of a [par] map makes an effect call
// (an 'eff' site, cx-private#2047) — read by a trial generation of the loop,
// undone whole (the map's fn literal is the loop's body, not a kid of the
// map's node, so cn_has_eff does not see it): such a map takes the serial
// native loop as its fallback, never the compiled tree's par_map (#2055)
fn (mut g NGen) par_body_has_eff(f &CFor) bool {
	if isnil(f) || !g.ok {
		return false
	}
	sn := g.snap()
	tl := g.tdecl.len
	neff0 := g.neff
	ncatch0 := g.ncatch
	np0 := if isnil(g.subs) { 0 } else { g.subs.psites.len }
	_, _ := g.gen_for(f)
	eff := g.neff > neff0 || g.hosts[sn.hosts..].any(it.kind == 'eff')
	g.undo(sn)
	g.tdecl.trim(tl)
	g.neff = neff0
	g.ncatch = ncatch0
	if !isnil(g.subs) {
		mut psubs := g.subs
		psubs.psites.trim(np0)
	}
	g.ok = true
	return eff
}

// par_body_has_dcall: the serial loop F of a [par] map calls a def the
// evaluator answers — a host site of a named call (NHost.name, no builtin or
// operator), read by a trial generation of the loop, undone whole as
// par_body_has_eff reads its effect calls (cx-private#2085)
fn (mut g NGen) par_body_has_dcall(f &CFor) bool {
	if isnil(f) || !g.ok {
		return false
	}
	sn := g.snap()
	tl := g.tdecl.len
	neff0 := g.neff
	ncatch0 := g.ncatch
	np0 := if isnil(g.subs) { 0 } else { g.subs.psites.len }
	_, _ := g.gen_for(f)
	dc := g.ok && g.hosts[sn.hosts..].any(it.kind == '' && it.name != '' && it.bname == '' && it.op == '')
	g.undo(sn)
	g.tdecl.trim(tl)
	g.neff = neff0
	g.ncatch = ncatch0
	if !isnil(g.subs) {
		mut psubs := g.subs
		psubs.psites.trim(np0)
	}
	g.ok = true
	return dc
}

// cn_has_eff: node N makes an effect call — an impure native (call_e) or a
// call of an impure def (cx-private#2047)
fn (g &NGen) cn_has_eff(n &CN) bool {
	if isnil(n) {
		return false
	}
	if n.k == .call_e {
		return true
	}
	if n.k == .call_d && !isnil(g.ds) {
		clp := scope_closure_ptr(g.ds, n.name)
		if !isnil(clp) && (clp.declared_impure || clp.has_effects) {
			return true
		}
	}
	for k in n.kids {
		if g.cn_has_eff(k) {
			return true
		}
	}
	return false
}

// cn_hostable: whether gen_cn_host_rt can host node N here (its refusals
// that need no generation: no def to run it in, a loop exit inside, a
// closure built under captures or a walker-hosted body's names)
fn (g &NGen) cn_hostable(n &CN) bool {
	mut cdp := g.root
	if g.inl.len > 0 {
		cdp = g.inl[g.inl.len - 1]
	}
	if isnil(cdp) || cn_leaves_loop(n) {
		return false
	}
	return !((!isnil(g.cap) || !isnil(g.host)) && cn_builds_closure(n))
}

// native_async_kept: a future's answer of shape T that points into the arena
// its body ran in — a string, an array or a record with no opaque value in it
// (cx-private#2046 family C piece 6, futures beyond scalar): on a thread its
// arena is kept and adopted by the spawner's at the join
fn native_async_kept(t &NTy) bool {
	return !t.errv && t.k in [.str, .arr, .rec] && !ty_has_opq(t)
}

// gen_async_thread generates the [?let]-bound future N (compiled_def.v
// async_admits: a pure body, a handle only awaited; cx-private#2046 family C
// piece 5) as a body run on a thread of its own: a static worker cxn_afK of
// the unit computes the body over a copy of the slots it reads and writes its
// answer into the env's first word; at the [?let] ctx->asy spawns it (the
// slots copied first), and the first [?await] joins it (ctx->asyw). Where
// ctx->asy answers no thread (a [par] worker's ctx, CX_NATIVE_ASYNC_THREAD=0)
// the body runs in place, as piece 4 runs it, in the same unit. Taken only when the body
// answers a scalar — or a string, array or record (piece 6), its arena kept
// for the join — and reads nothing but slots that hold scalars: no host or
// effect call, no self call, no [par] site, no loop exit, no pointer slot
// (whose arena the spawner could give back before the join).
fn (mut g NGen) gen_async_thread(n &CN, s int) ?(string, &NTy) {
	body := n.kids[0]
	// CX_NATIVE_ASYNC_THREAD is read by ctx->asy at run time, never here: one
	// unit (one image key) serves both, its in-place arm when asy answers nil
	if isnil(body) || cn_leaves_loop(body) || isnil(g.subs) {
		return none
	}
	sn := g.snap()
	tl := g.tdecl.len
	neff0 := g.neff
	ncatch0 := g.ncatch
	np0 := g.subs.psites.len
	fv, ft := g.gen(body)
	text := g.b.after(sn.blen)
	td := g.tdecl[tl..].clone()
	keep := native_async_kept(ft)
	mut ok := g.ok && (ft.k in [.i64_, .f64_, .bool_] || keep) && !ft.errv && g.hosts.len == sn.hosts
		&& g.selfs == sn.selfs && g.neff == neff0 && g.subs.psites.len == np0
	// the slots the body reads, by their C names; a word of the caller's
	// frame (its arguments, its answer) refuses the thread
	mut ids := map[int]bool{}
	whole := text + ' ' + fv + ' ' + td.join(' ')
	mut i := 0
	for ok && i < whole.len {
		c := whole[i]
		if !(c.is_letter() || c == `_`) {
			i++
			continue
		}
		j0 := i
		for i < whole.len && (whole[i].is_letter() || whole[i].is_digit() || whole[i] == `_`) {
			i++
		}
		if j0 > 0 && (whole[j0 - 1].is_digit() || whole[j0 - 1] == `.` || whole[j0 - 1] == `>`) {
			continue
		}
		word := whole[j0..i]
		if word in ['a', 'out', 'fmtf'] {
			ok = false
			break
		}
		if word.len > 3 && word[0] == `v` && word[word.len - 2] == `_`
			&& word[word.len - 1] in [`i`, `f`, `b`, `p`]
			&& word[1..word.len - 2].bytes().all(it.is_digit()) {
			if word[word.len - 1] == `p` {
				ok = false
				break
			}
			ids[word[1..word.len - 2].int()] = true
		}
	}
	if !ok {
		g.undo(sn)
		g.tdecl.trim(tl)
		g.neff = neff0
		g.ncatch = ncatch0
		mut psubs := g.subs
		psubs.psites.trim(np0)
		if native_trace {
			native_tr('cx-native: future kept in place (${if g.why != '' { g.why } else { 'not a scalar body over scalar slots' }})')
		}
		return none
	}
	g.b.go_back_to(sn.blen)
	g.tdecl.trim(tl)
	if 'cxn_pl' !in g.helpers {
		g.helpers['cxn_pl'] = true
		g.sdecl << native_par_types
	}
	mut ns := 1
	for id, _ in ids {
		if id + 1 > ns {
			ns = id + 1
		}
	}
	g.fid++
	k := g.fid
	mut w := strings.new_builder(text.len + 1024)
	w.writeln('static int cxn_af${k}(const void* pw_c, void* pw_v, int64_t pw_lo, int64_t pw_hi) {')
	w.writeln('  const cxn_ctx* ctx = (const cxn_ctx*)pw_c; cxn_sl* pw_sl = (cxn_sl*)((uint64_t*)pw_v + 1); (void)pw_lo; (void)pw_hi; (void)pw_sl;')
	for id, _ in ids {
		w.writeln('  int64_t v${id}_i = pw_sl[${id}].i; double v${id}_f = pw_sl[${id}].f; int v${id}_b = pw_sl[${id}].b;')
	}
	for d in td {
		w.writeln(d)
	}
	w.write_string(text)
	w.writeln('  ((uint64_t*)pw_v)[0] = ${enc(fv, ft)};')
	w.writeln('  return 0;')
	w.writeln('}')
	mut subs := g.subs
	subs.defs << w.str()
	h := 'as_h${k}'
	e := 'as_e${k}'
	r := g.t(ft)
	g.tdecl << '  struct { uint64_t r; cxn_sl sl[${ns}]; } ${e}; void* ${h} = 0;'
	g.b.writeln('  ${h} = 0;')
	g.b.writeln('  if (ctx->asy != 0) {')
	for id, _ in ids {
		g.b.writeln('    ${e}.sl[${id}].i = v${id}_i; ${e}.sl[${id}].f = v${id}_f; ${e}.sl[${id}].b = v${id}_b;')
	}
	g.b.writeln('    ${e}.r = 0; ${h} = ctx->asy(ctx, cxn_af${k}, &${e}, (int64_t)sizeof(${e}), ${int(keep)});')
	g.b.writeln('  }')
	// no thread: the body in place (piece 4)
	g.b.writeln('  if (!${h}) {')
	iv, it := g.gen(body)
	if !g.ok || !ty_eq(it, ft) {
		return g.fail()
	}
	g.b.writeln('  ${r} = ${iv};')
	g.b.writeln('  }')
	g.afut[s + g.soff] = NAFut{
		h: h
		r: r
		t: ft
	}
	return r, ft
}

// gen_par_native generates the [par] map whose loop is F (one generator over
// an int [$range LO HI] — BASE holds LO — or over the array SRC of shape STS;
// CNT items) as a native parallel loop (cx-private#1934): a worker function
// runs the loop over the items [lo, hi) — the range's values from BASE + lo,
// or a copy of those items of the array — into its own arena and writes its
// answers into the caller's array R at lo; native_par_run (ctx->par) runs
// the workers on threads. Spectral-norm's [par] map above the bound ran
// through the evaluator's par_map: the vector converted to nodes per call,
// back to native per worker, and the answers back as nodes (about 2.3 MB of
// collected bytes per call at N=5500). Only a loop whose answers are scalars
// (written into R as they are) and whose body makes no host call and reads
// nothing of the caller's but its slots is taken.
//
// The worker is generated at the map's first run above the bound, not with
// its caller (RULED (a2), 23:53 ET 11-15): a built executable generates each
// def's C at the def's first call to find its linked function by key, and
// generating the worker there was most of the ~1 MB spectral-norm's
// executable peaked higher at N=1, where the map never runs above the bound
// (9.39 vs 8.22 MB with CX_NATIVE_PAR_LOOP=0). The caller's C names no
// worker: the site is kept with the unit (NParSite: the loop, the shapes and
// the generator's state here), the caller copies every slot it has into the
// site's env (cxn_pl) and asks ctx->parw for the site's worker
// (native_par_worker: generated and built, or linked from the image, once).
// The answer is the name of a C int that is 1 when R holds the answer, none
// when the loop is not taken (the caller keeps the par_map alone); a site
// whose worker is refused answers 0 there, and the par_map runs.
fn (mut g NGen) gen_par_native(f &CFor, base string, src string, sts &NTy, cnt string, t &NTy, r string) ?string {
	if isnil(f) || isnil(g.subs) || f.steps.len != 1 || f.steps[0].kind != .gen
		|| !isnil(f.steps[0].skip) || !isnil(f.steps[0].chunk) || f.take >= 0 || f.ptake >= 0
		|| t.k != .arr || isnil(t.elem) || t.elem.k == .never || cnt == '' {
		return none
	}
	// an opaque item (a row's [$bytes:pack] answer, held as the yield: the
	// shape that may be an err, NTy.merr — mandelbrot's card port,
	// https://github.com/cx-home/cx-private/issues/2119) is taken when it is
	// one opaque value — never the shape that is an err alone, nor one that
	// holds opaque values — and the worker makes it on its own host ctx
	// (native_par_worker_src): each worker answers the index in its own
	// opaque list, an err kept as the item as the walker keeps it, and the
	// caller's thread takes the values at the join (native_par_join_opqs)
	opq := t.elem.k == .opq && (!t.elem.errv || t.elem.merr) && native_par_bytes_on
	if (t.elem.k == .opq && !opq) || (!opq && (t.elem.errv || ty_has_opq(t.elem))) {
		return none
	}
	if (base == '' && src == '') || !native_par_loop_on {
		return none
	}
	// the commands' [effects] narrowings over the site: a share that calls a
	// command is refused; one that makes an effect call runs under the
	// narrowings of the def generated and the defs inlined to here (none
	// known: refused)
	mut seen := map[voidptr]bool{}
	mut share_eff := g.cn_has_eff(f.yield)
	if native_par_calls_cmd(f.yield, g.ds, 0, mut seen) {
		return none
	}
	for s in f.steps {
		if native_par_calls_cmd(s.expr, g.ds, 0, mut seen) {
			return none
		}
		share_eff = share_eff || g.cn_has_eff(s.expr)
	}
	mut cds := [g.root]
	cds << g.inl
	narrow := native_par_narrows(g.ds, cds) or {
		if share_eff {
			return none
		}
		[]NParNarrow{}
	}
	mut subs := g.subs
	id := subs.psites.len
	ns := g.nslots
	subs.psites << &NParSite{
		f:       unsafe { f }
		base:    base != ''
		sts:     unsafe { sts }
		t:       unsafe { t }
		nslots:  ns
		soff:    g.soff
		st:      g.st.clone()
		ds:      unsafe { g.ds }
		prog:    unsafe { g.prog }
		cap:     unsafe { g.cap }
		host:    unsafe { g.host }
		root:    g.root
		rsig:    g.rsig.clone()
		self_rt: unsafe { g.self_rt }
		inl:     g.inl.clone()
		depth:   g.depth
		lhint:   g.lhint.clone()
		frees:   g.frees.clone()
		fslot:   g.fslot.clone()
		ftys:    g.ftys.clone()
		fname:   g.fname
		narg:    g.narg
		nfree:   g.nfree
		narrow:  narrow
		ptr:     t.elem.k !in [.i64_, .f64_, .bool_] && !opq
		segs:    g.psegs.clone()
		opq:     opq
	}
	if 'cxn_pl' !in g.helpers {
		g.helpers['cxn_pl'] = true
		g.sdecl << native_par_types
	}
	okv := g.t(nty(.bool_))
	g.fid++
	k := g.fid
	g.b.writeln('  { void* pw_w${k} = ctx->par != 0 && ctx->parw != 0 ? ctx->parw(ctx->hctx, ${id}) : 0; ${okv} = 0;')
	g.b.writeln('    if (pw_w${k}) { cxn_sl pw_s${k}[${if ns > 0 { ns } else { 1 }}]; cxn_pl pw_e${k};')
	g.b.writeln('    pw_e${k}.out = cxn_arr(ctx, ${cnt}); if (!pw_e${k}.out) return 1; pw_e${k}.out->n = ${cnt};')
	g.b.writeln('    pw_e${k}.src = ${if src != '' { src } else { '0' }}; pw_e${k}.base = ${if base != '' { base } else { '0' }}; pw_e${k}.sl = pw_s${k};')
	for i in 0 .. ns {
		g.b.writeln('    pw_s${k}[${i}].i = v${i}_i; pw_s${k}[${i}].f = v${i}_f; pw_s${k}[${i}].b = v${i}_b; pw_s${k}[${i}].p = v${i}_p;')
	}
	// 2: a worker stopped after an effect acted — the run stops, never
	// running the map again (native_par_settle)
	g.b.writeln('    { int pw_r${k} = ctx->par(ctx, ${cnt}, (int (*)(const void*, void*, int64_t, int64_t))pw_w${k}, &pw_e${k}); if (pw_r${k} == 2) return 1; ${okv} = pw_r${k} == 0; }')
	g.b.writeln('    if (${okv}) ${r} = pw_e${k}.out; } }')
	if native_trace {
		native_tr('cx-native: [par] map site ${id}: its worker at its first run above the bound')
	}
	return okv
}

// NParSite is a [par] map site of a generated unit (gen_par_native): what
// generating its worker needs — the map's loop, its source's form (a range's
// low end, or an array of shape sts), the answer's shape, and the generator's
// state at the site (the slots it had and their shapes, the free names, the
// def) — and the worker once generated (native_par_worker): state 0 untried,
// 1 building, 2 ready (wf), 3 refused.
@[heap]
struct NParSite {
mut:
	f       &CFor = unsafe { nil }
	base    bool
	sts     &NTy = unsafe { nil }
	// segs: a literal source of several shapes (gen_par_segs), each
	// segment's array shape in order; src is then the array of the
	// segments' arrays (cx-private#2121)
	segs    []&NTy
	t       &NTy = unsafe { nil }
	nslots  int
	soff    int
	st      map[int]&NTy
	ds      &Scope        = unsafe { nil }
	prog    &ProgramState = unsafe { nil }
	cap     &map[string]cx.Node = unsafe { nil }
	host    &MatchEnv = unsafe { nil }
	root    voidptr
	rsig    []&NTy
	self_rt &NTy = unsafe { nil }
	inl     []voidptr
	depth   int
	lhint   map[string]&NTy
	frees   []NFree
	fslot   map[string]int
	ftys    []&NTy
	fname   string
	narg    string
	nfree   string
	state   int
	wf      voidptr
	// whosts: the worker unit's host sites (its own ids), run on the
	// worker's host ctx (native_par_part_h)
	whosts []NHost
	// weff: one of them is an 'eff' site (cx-private#2047)
	weff bool
	// narrow: the commands' [effects] narrowings in force at the site
	// (native_par_narrows), pushed on each worker over the capabilities it
	// adopted from its caller (native_par_part_h)
	narrow []NParNarrow
	// ptr: the answers are collections, strings or records — words pointing
	// into the worker's arena, which the caller's arena adopts (piece 3,
	// native_arena_adopt) instead of the worker giving it back
	ptr bool
	// opq: the answers are opaque values, each an index in its worker's
	// opaque list, taken into the caller's at the join (native_par_join_opqs,
	// https://github.com/cx-home/cx-private/issues/2119) — no word of the
	// worker's arena, so such a site is never ptr (its arenas go back)
	opq bool
	// lz: a site of a unit OUT linked from its record (state 4, lazy): what
	// generating the unit again needs to fill it (native_par_lazy_fill)
	lz &NParLazy = unsafe { nil }
	// wk: a lazy site's worker key from its record (W<i>,<key>,<ptr>;): its
	// first ask links that worker from the image, nothing generated
	// (native_par_worker, cx-core-code#268); 0 when the record names none
	wk u64
	// rid, ridx: the training run's record of the site's unit and the
	// site's place in it, where its built worker's key is written
	rid  string
	ridx int
	// rds: that unit's defining scope, which the record's scopes are named
	// against (a worker's host sites written with it: Y<n>;)
	rds &Scope = unsafe { nil }
}

// NParLazy is a unit OUT took from its record whose [par] map sites are not
// filled yet (cx-core-code#268): a site holds the generator's state at the
// map, so the record names the sites by count only, and the unit's generation
// — the run-time work the record spares at every start — runs once, at a
// site's first ask (native_par_worker), the map above the bound. Below the
// bound no site is asked and nothing is generated. The call's identity as it
// was taken: the def, its scope, capture, shapes, program, hosting frame, the
// noted answer, and the record's key the generation must answer again.
@[heap]
struct NParLazy {
mut:
	cd    &CompiledDef = unsafe { nil }
	ds    &Scope       = unsafe { nil }
	cap   &map[string]cx.Node = unsafe { nil }
	sig   []&NTy
	prog  &ProgramState = unsafe { nil }
	host  &MatchEnv     = unsafe { nil }
	held  bool
	rhint &NTy = unsafe { nil }
	key   u64
	sites []&NParSite
	// nhosts: the record's host site count; ghosts / gnps: the unit's host
	// sites and [par] sites generated again (native_lazy_gen), read by a
	// lazy 'cn' site's fill (cx-core-code#268)
	nhosts int
	// gf: the record's G (g_native_gen_okf): the switches the training run's
	// generation answered under
	gf     int
	ghosts []NHost
	gnps   []&NParSite
	// done: generated again, or tried (under g_native_mu); gok: the
	// generation answered the record's key and counts; ok: every [par] site
	// filled
	done bool
	gok  bool
	ok   bool
}

// NParNarrow is a command's [effects] narrowing (code.md §12.2.7): its declared
// capabilities, and its defining scope (the owner caps_push_effects_narrowed
// records, as invoke_closure_lx passes it)
struct NParNarrow {
	caps  []string
	owner voidptr
}

// native_par_narrows: the [effects] narrowings in force at a [par] map site,
// outermost first — of the def generated (CDS[0]) and of each def inlined to
// the site (the rest) that is a command. The walker narrows the active set over
// a command's body (invoke_closure_lx) and its [par] workers adopt that set, so
// a native worker of the command must run under the same set whatever its
// caller's thread holds (conformance code.cxd cmd-002 under a [par] map). none
// when a def is not found among DS's closures (or those of the modules DS
// imports): its narrowing is unknown.
fn native_par_narrows(ds &Scope, cds []voidptr) ?[]NParNarrow {
	mut out := []NParNarrow{}
	for cd in cds {
		if isnil(cd) {
			continue
		}
		n := native_par_narrow_of(ds, cd)?
		if n.owner != unsafe { nil } {
			out << n
		}
	}
	return out
}

// native_par_narrow_of: the narrowing of the def whose compiled tree is CD (an
// empty one, owner nil, when that def is not a command); none when no closure
// of DS or of a module DS imports has that tree
fn native_par_narrow_of(ds &Scope, cd voidptr) ?NParNarrow {
	if !isnil(cd) && unsafe { &CompiledDef(cd) }.top {
		// a program's top-level form (cx-private#1934 family D) is no def's
		// tree and no command: the run's own capabilities, no narrowing
		return NParNarrow{}
	}
	if isnil(ds) {
		return none
	}
	for _, c in ds.closures {
		// a def not looked up yet has no compiled form
		if !c.is_pending() && voidptr(c.compiled()) == cd {
			return native_par_narrow_cl(*c)
		}
	}
	for _, a in ds.aliases {
		ascope := a.peek_scope()
		if isnil(ascope) {
			continue
		}
		for _, c in ascope.closures {
			if !c.is_pending() && voidptr(c.compiled()) == cd {
				return native_par_narrow_cl(*c)
			}
		}
	}
	return none
}

fn native_par_narrow_cl(c Closure) NParNarrow {
	if !c.has_effects {
		return NParNarrow{}
	}
	return NParNarrow{
		caps:  c.effects_caps()
		owner: voidptr(c.defining_scope)
	}
}

// native_par_calls_cmd: node N (a [par] map's share) calls a command, itself or
// through the defs it calls (their compiled trees, to depth 8). A command's
// effect sites inlined into the worker carry no narrowing of their own, so the
// worker is refused and the map runs as the evaluator's par_map does
fn native_par_calls_cmd(n &CN, ds &Scope, depth int, mut seen map[voidptr]bool) bool {
	if isnil(n) {
		return false
	}
	if n.k == .call_d && !isnil(ds) {
		clp := scope_closure_ptr(ds, n.name)
		if !isnil(clp) {
			if clp.has_effects {
				return true
			}
			cd := clp.compiled()
			if !isnil(cd) && !isnil(cd.root) && voidptr(cd) !in seen {
				if depth >= 8 {
					return true
				}
				seen[voidptr(cd)] = true
				if native_par_calls_cmd(cd.root, clp.defining_scope, depth + 1, mut seen) {
					return true
				}
			}
		}
	}
	for k in n.kids {
		if native_par_calls_cmd(k, ds, depth, mut seen) {
			return true
		}
	}
	return false
}

// native_par_types: a [par] map site's env, the same in the caller's unit and
// in its worker's: every slot the caller had at the site (cxn_sl; the worker
// reads the ones it uses into its own), the answer array, and the source
// array or the range's low end
const native_par_types = 'typedef struct { int64_t i; double f; int b; void* p; } cxn_sl;\ntypedef struct { cxa* out; cxa* src; int64_t base; cxn_sl* sl; } cxn_pl;'

// native_wgc_helpers: the windows group count of gen_for_group_order
// (cx-private#2121, S4: k-nucleotide's frequency tables — 125 M windows of a
// table, one hash over the window's bytes and one compare through the group's
// header each, on one thread, ~0.7 s of box-p wall a table). cxn_wt is a table
// of groups in first-appearance order (each its first window's offset, its
// count, its packed key) in malloc'd arrays, its slots open-addressed;
// cxn_wt_count counts the windows at [lo, hi) of S into it — a window of at
// most 8 bytes as its bytes packed in a u64, rolled in one byte a step (at
// most 2 bytes: counted in a direct table, four banks by the window's
// offset, so a run of one letter is not one chain of increments);
// cxn_wgc answers the groups of the windows of K bytes at 0 … NW - 1, on the
// calling thread. CX_NATIVE_WIN_PACK=0 hashes and compares the bytes at any
// K; the switch is read at run time (getenv), so one binary gives both arms.
// The answer's table is the caller's to free (cxn_wt_free).
const native_wgc_helpers = r'typedef struct { int64_t ng, cap, hn; int64_t* first; int64_t* cnt; uint64_t* pk; int64_t* ht; } cxn_wt;
static void cxn_wt_free(cxn_wt* t) { free(t->first); free(t->cnt); free(t->pk); free(t->ht); t->first = 0; t->cnt = 0; t->pk = 0; t->ht = 0; t->ng = 0; }
static int cxn_wt_init(cxn_wt* t) { t->ng = 0; t->cap = 32; t->hn = 64; t->first = (int64_t*)malloc(8 * 32); t->cnt = (int64_t*)malloc(8 * 32); t->pk = (uint64_t*)malloc(8 * 32); t->ht = (int64_t*)calloc(64, 8); if (!t->first || !t->cnt || !t->pk || !t->ht) { cxn_wt_free(t); return 1; } return 0; }
static inline uint64_t cxn_wt_hb(const uint8_t* p, int64_t k) { uint64_t h = 1469598103934665603ULL; int64_t q; for (q = 0; q < k; q++) { h ^= p[q]; h *= 1099511628211ULL; } return h; }
static inline uint64_t cxn_wt_hp(uint64_t v) { v *= 0x9E3779B97F4A7C15ULL; return v ^ (v >> 31); }
static int cxn_wt_room(cxn_wt* t, const uint8_t* s, int64_t k, int pk) {
  if (t->ng >= t->cap) { int64_t nc = 2 * t->cap; int64_t* f = (int64_t*)realloc(t->first, 8 * (size_t)nc); if (!f) return 1; t->first = f; f = (int64_t*)realloc(t->cnt, 8 * (size_t)nc); if (!f) return 1; t->cnt = f; uint64_t* p = (uint64_t*)realloc(t->pk, 8 * (size_t)nc); if (!p) return 1; t->pk = p; t->cap = nc; }
  if (2 * (t->ng + 1) >= t->hn) { int64_t nh = 2 * t->hn, m = nh - 1, r, j; int64_t* nt = (int64_t*)calloc((size_t)nh, 8); if (!nt) return 1;
    for (r = 0; r < t->ng; r++) { uint64_t h = pk ? cxn_wt_hp(t->pk[r]) : cxn_wt_hb(s + t->first[r], k); j = (int64_t)(h & (uint64_t)m); while (nt[j]) j = (j + 1) & m; nt[j] = r + 1; }
    free(t->ht); t->ht = nt; t->hn = nh; }
  return 0;
}
static inline int cxn_wt_add(cxn_wt* t, const uint8_t* s, int64_t k, int pk, int64_t off, uint64_t v, int64_t c) {
  for (;;) {
    uint64_t h = pk ? cxn_wt_hp(v) : cxn_wt_hb(s + off, k); int64_t m = t->hn - 1, j = (int64_t)(h & (uint64_t)m), g;
    while ((g = t->ht[j]) != 0) {
      if (pk ? t->pk[g - 1] == v : memcmp(s + t->first[g - 1], s + off, (size_t)k) == 0) { t->cnt[g - 1] += c; return 0; }
      j = (j + 1) & m;
    }
    if (t->ng < t->cap && 2 * (t->ng + 1) < t->hn) { t->first[t->ng] = off; t->cnt[t->ng] = c; t->pk[t->ng] = v; t->ng++; t->ht[j] = t->ng; return 0; }
    if (cxn_wt_room(t, s, k, pk)) return 1;
  }
}
static int cxn_wt_count(cxn_wt* t, const uint8_t* s, int64_t k, int pk, int64_t lo, int64_t hi, volatile int* sig) {
  int64_t i, q; uint64_t v = 0, mask;
  if (lo >= hi) return 0;
  if (pk && k <= 2) {
    int64_t nv = k == 1 ? 256 : 65536, no = 0, c; uint64_t u; int r = 0;
    int64_t* dc = (int64_t*)calloc((size_t)(4 * nv), 8); uint8_t* sn = (uint8_t*)calloc((size_t)nv, 1); int64_t* fo = (int64_t*)malloc(8 * (size_t)nv); uint32_t* od = (uint32_t*)malloc(4 * (size_t)nv);
    if (dc && sn && fo && od) {
      mask = k == 1 ? 255 : 65535;
      for (q = 0; q < k - 1; q++) v = (v << 8) | s[lo + q];
      for (i = lo; i < hi; i++) { if (!(i & 65535) && *sig) { r = 1; break; } v = ((v << 8) | s[i + k - 1]) & mask; if (!sn[v]) { sn[v] = 1; od[no] = (uint32_t)v; fo[no++] = i; } dc[(i & 3) * nv + (int64_t)v]++; }
      for (q = 0; r == 0 && q < no; q++) { u = od[q]; c = dc[u] + dc[nv + u] + dc[2 * nv + u] + dc[3 * nv + u]; if (cxn_wt_add(t, s, k, 1, fo[q], u, c)) r = 1; }
    } else r = 1;
    free(dc); free(sn); free(fo); free(od);
    return r;
  }
  if (pk) {
    mask = k >= 8 ? ~0ULL : ((1ULL << (8 * k)) - 1);
    for (q = 0; q < k - 1; q++) v = (v << 8) | s[lo + q];
    for (i = lo; i < hi; i++) { if (!(i & 65535) && *sig) return 1; v = ((v << 8) | s[i + k - 1]) & mask; if (cxn_wt_add(t, s, k, 1, i, v, 1)) return 1; }
  } else {
    for (i = lo; i < hi; i++) { if (!(i & 65535) && *sig) return 1; if (cxn_wt_add(t, s, k, 0, i, 0, 1)) return 1; }
  }
  return 0;
}
static int cxn_wsw(const char* name) { const char* e = getenv(name); return !(e && e[0] == 48 && e[1] == 0); }
static int cxn_wgc(const cxn_ctx* ctx, const uint8_t* s, int64_t k, int64_t nw, cxn_wt* out) {
  int pk = k <= 8 && cxn_wsw("CX_NATIVE_WIN_PACK");
  if (cxn_wt_init(out)) return 1;
  if (cxn_wt_count(out, s, k, pk, 0, nw, ctx->sig)) { cxn_wt_free(out); return 1; }
  return 0;
}'

// g_native_pw_mu guards each [par] map site's state and worker
__global g_native_pw_mu = sync.new_mutex()

// g_native_pw_sites: each built worker's site, by its function (native_par_run
// finds the worker's host sites there)
__global g_native_pw_sites = map[u64]&NParSite{}

// native_par_site_of: worker WF's site, nil when it has none
fn native_par_site_of(wf voidptr) &NParSite {
	g_native_pw_mu.lock()
	ps := g_native_pw_sites[u64(wf)] or { unsafe { &NParSite(nil) } }
	g_native_pw_mu.unlock()
	return ps
}

// native_par_worker is ctx->parw: the worker of the unit's [par] map site
// SITE (gen_par_native), nil when there is none and the map runs the
// evaluator's par_map. It is generated at the site's first ask, once: on the
// calling thread in a built executable (linked from its image), in a
// training run (its source emitted for the image) and under CX_NATIVE=sync;
// elsewhere built on a thread of its own, the par_map serving the map
// meanwhile.
fn native_par_worker(hp voidptr, site i64) voidptr {
	hc := unsafe { &NHostCtx(hp) }
	if isnil(hc) || site < 0 || site >= i64(hc.psites.len) {
		return unsafe { nil }
	}
	mut ps := hc.psites[int(site)]
	g_native_pw_mu.lock()
	st := ps.state
	wf := ps.wf
	if st == 0 || st == 4 {
		ps.state = 1
	}
	g_native_pw_mu.unlock()
	if st == 2 {
		return wf
	}
	if st == 4 && ps.wk != 0 && native_aot && native_parwrec_on {
		// the record names the site's worker (W<i>,<key>,<ptr>;): linked
		// from the image by its key, no unit and no worker source generated
		// (cx-core-code#268); a key the image does not hold fills the site
		// from the unit generated again, as below
		if f := native_aot_find(ps.wk) {
			g_native_pw_mu.lock()
			ps.wf = f
			ps.state = 2
			// found by its worker as a built one is: its host sites (the
			// record's Y<n>;) or its answers' arenas
			if ps.whosts.len > 0 || ps.ptr {
				g_native_pw_sites[u64(f)] = ps
			}
			g_native_pw_mu.unlock()
			if native_trace {
				native_tr('cx-native: [par] site ${site}: its worker linked from the record ${ps.wk:016x}')
			}
			return f
		}
	}
	if st == 4 {
		// a site of a unit taken from its record: the unit is generated
		// again to fill its sites, once (native_par_lazy_fill); refused, the
		// map runs its serial native loop as below the bound
		if !native_par_lazy_fill(ps) {
			g_native_pw_mu.lock()
			ps.state = 3
			g_native_pw_mu.unlock()
			return unsafe { nil }
		}
	} else if st != 0 {
		return unsafe { nil }
	}
	if native_sync || native_aot || native_train {
		native_par_worker_build(ps, false)
		g_native_pw_mu.lock()
		mut w := unsafe { voidptr(nil) }
		if ps.state == 2 {
			w = ps.wf
		}
		g_native_pw_mu.unlock()
		return w
	}
	spawn native_par_worker_build(ps, false)
	return unsafe { nil }
}

// native_par_worker_build generates site PS's worker (under g_native_mu, as
// every generation is; HELD: the caller holds it) and builds or links it, then
// publishes it — or the site's refusal
fn native_par_worker_build(ps0 &NParSite, held bool) {
	mut ps := unsafe { ps0 }
	if !held {
		g_native_mu.lock()
	}
	src := native_par_worker_src_call(ps) or { '' }
	// the training run writes a worker that makes no host call into its
	// unit's record by key (W<i>,<key>,<ptr>;), before the worker is
	// emitted (native_load_x writes the records with it): OUT links it at
	// the site's first ask with nothing generated (cx-core-code#268)
	if native_train && src != '' && ps.rid != '' && ps.narrow.len == 0 {
		if line := g_native_recs[ps.rid] {
			if !line.contains('W${ps.ridx},') {
				if wy := native_rec_worker(ps) {
					wk := fnv1a.sum64_string(src + native_cflags)
					native_rec_note(ps.rid, line + 'W${ps.ridx},${wk:016x},${if ps.ptr { '1' } else { '0' }};${if ps.opq { 'Q;' } else { '' }}${wy}')
				}
			}
		}
	}
	if !held {
		g_native_mu.unlock()
	}
	mut wf := unsafe { voidptr(nil) }
	mut tier := 0
	if src != '' {
		wf, tier = native_par_load(src)
	}
	g_native_pw_mu.lock()
	ps.wf = wf
	ps.state = if isnil(wf) { 3 } else { 2 }
	// a site is found by its worker when the run needs it: one with host
	// sites, or one answering collections (its workers' arenas are kept)
	if !isnil(wf) && (ps.whosts.len > 0 || ps.ptr) {
		g_native_pw_sites[u64(wf)] = ps
	}
	g_native_pw_mu.unlock()
	if tier == 1 {
		// tcc built the worker: the optimizing build replaces it when ready
		native_swap_later(unsafe { nil }, ps, src)
	}
}

// native_par_lazy_sites: the record's [par] map sites, each lazy (state 4)
// over one NParLazy holding the call's identity as taken — none when the
// record has none (cx-core-code#268)
fn native_par_lazy_sites(rec NRec, cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, sig []&NTy, prog &ProgramState, host &MatchEnv, held bool) ([]&NParSite, &NParLazy) {
	if rec.npsites < 1 && rec.clazy.len == 0 {
		return []&NParSite{}, unsafe { nil }
	}
	mut lz := &NParLazy{
		cd:    unsafe { cd }
		ds:    unsafe { ds }
		cap:   unsafe { cap }
		sig:   sig.clone()
		prog:  unsafe { prog }
		host:  unsafe { host }
		held:  held
		rhint:  unsafe { cd.native.rhint }
		key:    rec.key
		nhosts: rec.hosts.len
		gf:     rec.gf
	}
	mut out := []&NParSite{cap: rec.npsites}
	for i in 0 .. rec.npsites {
		wh := if i < rec.wh.len { rec.wh[i] } else { []NHost{} }
		out << &NParSite{
			state:  4
			lz:     lz
			wk:     if i < rec.wk.len { rec.wk[i] } else { u64(0) }
			ptr:    i < rec.wptr.len && rec.wptr[i]
			opq:    i < rec.wopq.len && rec.wopq[i]
			whosts: wh
			weff:   wh.any(it.kind == 'eff')
		}
	}
	lz.sites = out.clone()
	return out, lz
}

// native_lazy_gen generates LZ's unit (taken from its record) again, once,
// with the noted answer it had when taken, under g_native_mu: true when the
// generation answers the record's key, [par] site count and host site count
// — its sites kept for the lazy [par] sites' and 'cn' sites' fills
fn native_lazy_gen(mut lz NParLazy) bool {
	if lz.done {
		return lz.gok
	}
	lz.done = true
	mut cdm := unsafe { &CompiledDef(lz.cd) }
	rh := cdm.native.rhint
	cdm.native.rhint = unsafe { lz.rhint }
	// the try that answered in the training run first (its switches, the
	// record's G): one generation, not every try before it; one that does
	// not answer the record's key is tried again as before, every switch off
	mut src := ''
	mut hosts := []NHost{}
	mut nps := []&NParSite{}
	mut got := false
	if lz.gf != 0 {
		g_native_gen_opq = lz.gf & 1 != 0
		g_native_gen_nohost = lz.gf & 2 != 0
		g_native_gen_nokleave = lz.gf & 4 != 0
		if s1, _, _, _, h1, n1 := native_gen_call(false, mut cdm, lz.ds, lz.cap, lz.sig,
			lz.prog, lz.host, lz.held)
		{
			if fnv1a.sum64_string(s1 + native_cflags) == lz.key {
				src, got = s1, true
				hosts = unsafe { h1 }
				nps = unsafe { n1 }
			}
		}
		g_native_gen_opq = false
		g_native_gen_nohost = false
		g_native_gen_nokleave = false
		if native_trace {
			native_tr('cx-native: lazy sites of ${lz.key:016x}: one try (switches ${lz.gf}) ${if got { 'answered' } else { 'did not answer: every try' }}')
		}
	}
	if !got {
		s2, _, _, _, h2, n2 := native_gen_call(false, mut cdm, lz.ds, lz.cap, lz.sig, lz.prog,
			lz.host, lz.held) or {
			cdm.native.rhint = unsafe { rh }
			if native_trace {
				native_tr('cx-native: lazy sites of ${lz.key:016x}: the unit does not generate again')
			}
			return false
		}
		src = s2
		hosts = unsafe { h2 }
		nps = unsafe { n2 }
	}
	cdm.native.rhint = unsafe { rh }
	k := fnv1a.sum64_string(src + native_cflags)
	if k != lz.key || nps.len != lz.sites.len || hosts.len != lz.nhosts {
		if native_trace {
			native_tr('cx-native: lazy sites of ${lz.key:016x}: generated ${k:016x} with ${nps.len} [par] sites and ${hosts.len} host sites, not the record\'s ${lz.sites.len} and ${lz.nhosts}')
		}
		return false
	}
	lz.ghosts = hosts
	lz.gnps = nps
	lz.gok = true
	return true
}

// native_cn_lazy_fill fills H, a 'cn' site (host site ID) of an inlined
// callee's node taken lazily from its unit's record, from the unit generated
// again (native_lazy_gen): its node, def, scope, slots and free names. False
// when the generation does not answer the record or its site ID is not a
// 'cn' site with a node — the site then leaves the call to the compiled tree,
// as a 'cn' site's bail does.
fn native_cn_lazy_fill(h &NHost, id int) bool {
	mut lz := unsafe { h.clz }
	if isnil(lz) {
		return true
	}
	g_native_mu.lock()
	mut ok := native_lazy_gen(mut lz) && id >= 0 && id < lz.ghosts.len
	if ok {
		gh := lz.ghosts[id]
		ok = gh.kind == 'cn' && !isnil(gh.cn) && !isnil(gh.cd)
		if ok {
			// the site in place (the unit's host array, which the native
			// code's calls read): a reader racing the copy sees the site's
			// own nil or count checks fail and bails, as a 'cn' site's bail
			mut hm := unsafe { &NHost(h) }
			unsafe {
				*hm = NHost{
					...*h
					ds:     gh.ds
					cd:     gh.cd
					cslots: gh.cslots.clone()
					cfree:  gh.cfree.clone()
					cn:     gh.cn
					clz:    nil
				}
			}
		}
	}
	g_native_mu.unlock()
	if native_trace {
		native_tr('cx-native: cn site ${id} of ${lz.key:016x}: ${if ok { 'filled' } else { 'not filled' }}')
	}
	return ok
}

// native_par_lazy_fill fills the sites of PS's unit (taken from its record)
// by generating the unit again, under g_native_mu, with the noted answer it
// had when taken: the generation must answer the record's key and its site
// count, or no site is filled (each runs its serial native loop). Each filled
// site is the generated one's state with its own ask state kept: the asked
// ones stay building (1), the others untried (0). Once per unit; true when
// PS is filled.
fn native_par_lazy_fill(ps &NParSite) bool {
	if isnil(ps.lz) {
		return false
	}
	mut lz := unsafe { ps.lz }
	g_native_mu.lock()
	if lz.ok {
		g_native_mu.unlock()
		return true
	}
	if lz.done && !lz.gok {
		g_native_mu.unlock()
		return false
	}
	if !native_lazy_gen(mut lz) {
		g_native_mu.unlock()
		return false
	}
	g_native_pw_mu.lock()
	for i, n in lz.gnps {
		mut site := lz.sites[i]
		st := site.state
		if st == 2 {
			// linked from its record's worker key (native_par_worker): kept
			continue
		}
		unsafe {
			*site = *n
		}
		site.state = if st == 4 { 0 } else { st }
	}
	lz.ok = true
	g_native_pw_mu.unlock()
	g_native_mu.unlock()
	if native_trace {
		native_tr('cx-native: [par] sites of ${lz.key:016x}: ${lz.gnps.len} filled')
	}
	return true
}

// native_par_load: native_load_x for a [par] worker site — nil, 0 when the
// build fails (the site falls back to the walker as before)
fn native_par_load(src string) (voidptr, int) {
	f, tier := native_load_x(src) or {
		if native_trace {
			native_tr('cx-native: build failed: ${err}')
		}
		return unsafe { nil }, 0
	}
	return f, tier
}

// NativePwGenHook is native_par_worker_src's shape: the generator, reached in the
// link kit through g_native_pw_gen as g_native_gen reaches native_gen_out, so an
// executable whose closure makes no compiled def links no generator for it
// either (cx-private#2008)
type NativePwGenHook = fn (ps &NParSite) ?string

__global g_native_pw_gen = NativePwGenHook(unsafe { nil })

// native_par_worker_src_call is native_par_worker_src, through g_native_pw_gen in
// the link kit
fn native_par_worker_src_call(ps &NParSite) ?string {
	$if cx_kit ? {
		if isnil(g_native_pw_gen) {
			return none
		}
		return g_native_pw_gen(ps)
	} $else {
		return native_par_worker_src(ps)
	}
}

// native_par_worker_src generates site PS's worker as a unit of its own,
// its function named cxn_main as every unit's is (native_load keys, builds
// or links it like a def's): the generator's state at the site again, the
// loop over the items [lo, hi) into the worker's arena, its answers written
// into the caller's array at lo. The worker reads only its own temporaries
// and the slots the site's env carries: a host call, a self call or a free
// name the caller does not read refuses it (none).
fn native_par_worker_src(ps &NParSite) ?string {
	C.atomic_fetch_add_u64(voidptr(&g_native_gen_live), 1)
	defer {
		C.atomic_fetch_sub_u64(voidptr(&g_native_gen_live), 1)
	}
	mut g := NGen{
		ds:      unsafe { ps.ds }
		prog:    unsafe { ps.prog }
		cap:     unsafe { ps.cap }
		host:    unsafe { ps.host }
		soff:    ps.soff
		nslots:  ps.nslots
		st:      ps.st.clone()
		root:    ps.root
		rsig:    ps.rsig.clone()
		self_rt: unsafe { ps.self_rt }
		inl:     ps.inl.clone()
		depth:   ps.depth
		lhint:   ps.lhint.clone()
		frees:   ps.frees.clone()
		fslot:   ps.fslot.clone()
		ftys:    ps.ftys.clone()
		fname:   ps.fname
		narg:    ps.narg
		nfree:   ps.nfree
		subs:    &NSubs{}
	}
	g.helpers['cxn_pl'] = true
	f := ps.f
	st := f.steps[0]
	mut expr := unsafe { &CN(nil) }
	if ps.base {
		slo := g.nslots - g.soff
		shi := slo + 1
		g.b.writeln('  ${g.sv(slo, nty(.i64_))} = pw_e->base + pw_lo; ${g.sv(shi, nty(.i64_))} = pw_e->base + pw_hi - 1;')
		g.set_sty(slo, nty(.i64_))
		g.set_sty(shi, nty(.i64_))
		expr = &CN{
			k:    .call_b
			name: 'range'
			kids: [&CN{
				k:    .local
				slot: slo
			}, &CN{
				k:    .local
				slot: shi
			}]
		}
	} else if ps.segs.len == 0 {
		sa := g.nslots - g.soff
		g.b.writeln('  { cxa* pw_s = cxn_arr(ctx, pw_hi - pw_lo); if (!pw_s) return 1; memcpy(pw_s->d, pw_e->src->d + pw_lo, 8 * (size_t)(pw_hi - pw_lo)); pw_s->n = pw_hi - pw_lo; ${g.sv(sa,
			ps.sts)} = pw_s; }')
		g.set_sty(sa, ps.sts)
		expr = &CN{
			k:    .local
			slot: sa
		}
	}
	f2 := &CFor{
		steps:    [
			CForStep{
				kind:  st.kind
				expr:  expr
				slots: st.slots.clone()
			},
		]
		take:     f.take
		ptake:    f.ptake
		yield:    f.yield
		yform:    f.yform
		oform:    f.oform
		nbar:     f.nbar
		ast:      f.ast
		src_bind: f.src_bind
	}
	mut wv := ''
	mut wt := nty(.never)
	if ps.segs.len > 0 {
		// a literal source of several shapes (gen_par_segs): the share
		// [lo, hi) meets each segment in turn, the loop generated once per
		// segment with the item's slot of that segment's shape, its answers
		// written at their own index (cx-private#2121)
		wv, wt = g.gen_par_segs_share(ps, f2)
	} else {
		g.mapfor = voidptr(f2)
		wv, wt = g.gen_for(f2)
	}
	// a host site in the share runs on the worker's own host ctx
	// (native_par_part_h); a name it calls that a binding of the caller's
	// env shadows is not the worker's
	mut ok := g.ok && ty_eq(wt, ps.t) && !wt.errv && g.selfs == 0 && g.frees.len == ps.frees.len
	if ok && g.neff > 0 && g.ncatch > 0 {
		// a catching form beside an effect call (cx-private#2047's rule)
		g.why = 'a catching form beside an effect call'
		ok = false
	}
	if ok && ps.opq && (g.hosts.any(it.kind == 'eff')
		|| !g.hosts.any(it.kind == '' && !isnil(it.rt) && it.rt.k == .opq)) {
		// an opaque answer is taken only as a value a host call of the share
		// made on the worker's own host ctx; an effect site's arena marks
		// trim the opaque list (NArena.opqs), so a share with one is refused
		g.why = 'opaque items not made by a host call of the share'
		ok = false
	}
	if ok && !isnil(ps.host) {
		for nm in g.hnames {
			if binding_shadows_def(ps.host, nm, ps.ds) {
				g.why = 'a host name ${nm} shadowed'
				ok = false
			}
		}
	}
	if ok && ps.segs.len == 0 {
		g.b.writeln('  if ((${wv})->n != pw_hi - pw_lo) return 1;')
		g.b.writeln('  memcpy(pw_e->out->d + pw_lo, (${wv})->d, 8 * (size_t)(pw_hi - pw_lo));')
	}
	body := g.pg_fill(g.b.str())
	// the slots the body reads that the caller had at the site, read from the
	// env; the arguments, the answer and a host call are not the worker's
	mut slots := map[string]bool{}
	if ok {
		mut i := 0
		for i < body.len {
			c := body[i]
			if !(c.is_letter() || c == `_`) {
				i++
				continue
			}
			j0 := i
			for i < body.len && (body[i].is_letter() || body[i].is_digit() || body[i] == `_`) {
				i++
			}
			if j0 > 0 && (body[j0 - 1].is_digit() || body[j0 - 1] == `.` || body[j0 - 1] == `>`) {
				continue
			}
			word := body[j0..i]
			if word in ['a', 'out', 'fmtf'] {
				ok = false
				break
			}
			if word.len > 3 && word[0] == `v` && word[word.len - 2] == `_`
				&& word[word.len - 1] in [`i`, `f`, `b`, `p`]
				&& word[1..word.len - 2].bytes().all(it.is_digit())
				&& word[1..word.len - 2].int() < ps.nslots {
				slots[word] = true
			}
		}
	}
	if !ok {
		if native_trace {
			native_tr('cx-native: [par] map not native (${g.why})')
		}
		return none
	}
	mut s := strings.new_builder(body.len + 8192)
	native_unit_head(mut s)
	s.writeln(native_par_types)
	for d in g.sdecl {
		s.writeln(d)
	}
	for d in g.subs.protos {
		s.writeln(d)
	}
	for d in g.subs.defs {
		s.write_string(d)
	}
	s.writeln('int cxn_main(const void* pw_c, void* pw_v, int64_t pw_lo, int64_t pw_hi) {')
	s.writeln('  const cxn_ctx* ctx = (const cxn_ctx*)pw_c; cxn_pl* pw_e = (cxn_pl*)pw_v;')
	for i in 0 .. g.nslots {
		s.writeln('  int64_t v${i}_i = 0; double v${i}_f = 0; int v${i}_b = 0; void* v${i}_p = 0;')
	}
	for d in g.tdecl {
		s.writeln(d)
	}
	mut sk := slots.keys()
	sk.sort()
	for v in sk {
		s.writeln('  ${v} = pw_e->sl[${v[1..v.len - 2]}].${v[v.len - 1..]};')
	}
	s.write_string(body)
	s.writeln('  return 0;')
	s.writeln('}')
	mut pm := unsafe { ps }
	pm.whosts = g.hosts.clone()
	pm.weff = g.hosts.any(it.kind == 'eff')
	if native_trace {
		native_tr('cx-native: map as a native [par] loop')
	}
	return s.str()
}

fn (mut g NGen) gen_cn_host(n &CN) (string, &NTy) {
	return g.gen_cn_host_rt(n, nty(.opq))
}

// gen_cn_host_rt is gen_cn_host with the answer read back as shape RT
fn (mut g NGen) gen_cn_host_rt(n &CN, rt &NTy) (string, &NTy) {
	mut cdp := g.root
	if g.inl.len > 0 {
		cdp = g.inl[g.inl.len - 1]
	}
	if isnil(cdp) || cn_leaves_loop(n) {
		g.why = 'iter_ ${n.name}: a loop exit inside'
		return g.fail()
	}
	if (!isnil(g.cap) || !isnil(g.host)) && cn_builds_closure(n) {
		g.why = 'iter_ ${n.name}: a closure built under captures'
		return g.fail()
	}
	cd := unsafe { &CompiledDef(cdp) }
	mut want := []int{}
	cn_slots_read(n, mut want)
	for sl in want {
		if sl in g.fnv {
			// the compiled tree would read a [?fn] value native code inlined
			// and never built (cx-private#2051): the let is generated again
			// with the value hosted
			g.why = 'iter_ ${n.name}: reads an inlined [?fn] value'
			return g.fail()
		}
		if lit := g.plit[sl] {
			// an inlined call's literal parameter, written for the compiled
			// tree's read
			lv, lt := g.gen(lit)
			if !g.ok || lt.k == .never {
				return g.fail()
			}
			g.plit.delete(sl)
			g.write_slot(sl, lt, lv)
		}
	}
	mut fnames := []string{}
	mut fcns := []&CN{}
	cn_frees_read(n, mut fnames, mut fcns)
	mut vals := []string{}
	mut tys := []&NTy{}
	mut hslots := []int{}
	for sl in want {
		if sl >= cd.nslots {
			continue
		}
		t := g.sty(sl) or { continue }
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${g.sv(sl, t)};')
		vals << tv
		tys << t
		hslots << sl
	}
	for fc in fcns {
		v, t := g.gen(fc)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		vals << tv
		tys << t
	}
	return g.gen_host_vals(vals, tys, NHost{
		kind:   'cn'
		cn:     n
		cd:     cd
		ds:     g.ds
		cslots: hslots
		cfree:  fnames
		tys:    tys
		rt:     rt
	})
}

// cn_slots_read collects the slots node N reads, once each: its .local reads
// anywhere below it, and the slots a lambda it builds captures from (CN.slots
// of a [?fn] value or a [?map]'s lambda).
fn cn_slots_read(n &CN, mut out []int) {
	if isnil(n) {
		return
	}
	if n.k == .local && n.slot !in out {
		out << n.slot
	}
	if n.k == .iter_ && n.name in ['fn_val', 'map_par', 'map_lazy'] {
		for sl in n.slots {
			if sl !in out {
				out << sl
			}
		}
	}
	for k in n.kids {
		cn_slots_read(k, mut out)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			cn_slots_read(st.expr, mut out)
			cn_slots_read(st.skip, mut out)
			cn_slots_read(st.chunk, mut out)
			if !isnil(st.bar) {
				cn_slots_read(st.bar.gkey, mut out)
				for k in st.bar.keys {
					cn_slots_read(k, mut out)
				}
			}
		}
		cn_slots_read(n.fr.yield, mut out)
	}
}

// cn_frees_read collects the free-name reads below N (each name once, with
// its node).
fn cn_frees_read(n &CN, mut names []string, mut nodes []&CN) {
	if isnil(n) {
		return
	}
	if n.k == .free && n.name !in names {
		names << n.name
		nodes << n
	}
	for k in n.kids {
		cn_frees_read(k, mut names, mut nodes)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			cn_frees_read(st.expr, mut names, mut nodes)
			cn_frees_read(st.skip, mut names, mut nodes)
			cn_frees_read(st.chunk, mut names, mut nodes)
			if !isnil(st.bar) {
				cn_frees_read(st.bar.gkey, mut names, mut nodes)
				for k in st.bar.keys {
					cn_frees_read(k, mut names, mut nodes)
				}
			}
		}
		cn_frees_read(n.fr.yield, mut names, mut nodes)
	}
}

// cn_leaves_loop: a break or continue below N (it would leave a loop the
// node does not hold)
fn cn_leaves_loop(n &CN) bool {
	if isnil(n) {
		return false
	}
	if n.k == .brk || n.k == .cont {
		return true
	}
	for k in n.kids {
		if cn_leaves_loop(k) {
			return true
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if cn_leaves_loop(st.expr) || cn_leaves_loop(st.skip) || cn_leaves_loop(st.chunk) {
				return true
			}
		}
		if cn_leaves_loop(n.fr.yield) {
			return true
		}
	}
	return false
}

// cn_builds_closure: N, or a node below it, builds a lambda
fn cn_builds_closure(n &CN) bool {
	if isnil(n) {
		return false
	}
	if n.k == .iter_ && n.name in ['fn_val', 'map_par', 'map_lazy'] {
		return true
	}
	for k in n.kids {
		if cn_builds_closure(k) {
			return true
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if cn_builds_closure(st.expr) {
				return true
			}
		}
		if cn_builds_closure(n.fr.yield) {
			return true
		}
	}
	return false
}

// gen_str is a [?str "… {hole} …"] (the compiled tree's str_ kind) inside a
// native def (cx-private#1962, DIVERGE-1: k-nucleotide's `[?str "{$n}\t{$s}\n"]`
// and binary-trees' report lines were refused at str_). The holes are read in
// order; each renders as render_str_hole_value renders it — a string as its
// bytes, an int in decimal (i64's str()), a bool as true / false, a float as
// cx_format_float writes it (through ctx->fmtf, cx-private#1967) — into one
// arena block, header then bytes, as str-join builds its answer. A hole of any
// other shape (a collection: the walker's refusal) refuses the def, naming it.
fn (mut g NGen) gen_str(n &CN) (string, &NTy) {
	if n.c.kinds.len != n.c.keys.len {
		return g.fail()
	}
	mut parts := []string{}
	mut kinds := []u8{}
	mut hi := 0
	for i, kd in n.c.kinds {
		if kd == 'lit' {
			if n.c.keys[i].len == 0 {
				continue
			}
			e, _ := g.str_lit(n.c.keys[i])
			parts << e
			kinds << `s`
			continue
		}
		if hi >= n.kids.len {
			return g.fail()
		}
		v, t := g.gen(n.kids[hi])
		hi++
		if !g.ok || t.k == .never {
			return g.fail()
		}
		k := match t.k {
			.str { `s` }
			.i64_ { `i` }
			.bool_ { `b` }
			.f64_ { `f` }
			else { u8(0) }
		}
		if k == 0 && t.k == .opq && (!t.errv || t.merr) {
			// an opaque hole: the walker's rendering, through the evaluator
			// (cx-private#1991). A hole that may be an err (NTy.merr: a step of
			// a held item, cx-core-code#304) renders too — render_str_hole_value
			// writes an err's compact image, as the walker's [?str] does; on
			// core main 7e57cef8 the hole was refused ('str_ hole m') and
			// native_elem_holes_test's gen fell to a compiled-tree site beside
			// its effect calls (cx-private#2055)
			ov := g.t(t)
			g.b.writeln('  ${ov} = ${v};')
			hs, _ := g.gen_host_vals([ov], [t], NHost{
				kind: 'strhole'
				tys:  [t]
				rt:   nty(.str)
			})
			if !g.ok {
				return g.fail()
			}
			parts << hs
			kinds << `s`
			continue
		}
		if k == 0 {
			if g.why == '' {
				g.why = 'str_ hole ${t.key()}'
			}
			return g.fail()
		}
		if k == `f` {
			// the evaluator's own text for the float, in the arena (#1967)
			fx := g.t(nty(.str))
			g.b.writeln('  ${fx} = (cxs*)ctx->fmtf(ctx->arena, ${v}); if (!${fx}) return 1;')
			parts << fx
			kinds << `s`
			continue
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		parts << tv
		kinds << k
	}
	if hi != n.kids.len {
		return g.fail()
	}
	if 'i64' !in g.helpers && kinds.contains(`i`) {
		g.helpers['i64'] = true
		g.sdecl << 'static int64_t cxn_i64_len(int64_t v) { uint64_t m = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v; int64_t n = v < 0 ? 2 : 1; while (m >= 10) { m /= 10; n++; } return n; }'
		g.sdecl << 'static int64_t cxn_i64_put(uint8_t* d, int64_t v) { uint8_t b[24]; int64_t k = 0, o = 0; uint64_t m = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v; do { b[k++] = (uint8_t)(48 + m % 10); m /= 10; } while (m); if (v < 0) d[o++] = 45; while (k) d[o++] = b[--k]; return o; }'
	}
	ln := g.t(nty(.i64_))
	r := g.t(nty(.str))
	g.b.writeln('  ${ln} = 0;')
	for j, p in parts {
		match kinds[j] {
			`s` { g.b.writeln('  ${ln} += ${p}->n;') }
			`i` { g.b.writeln('  ${ln} += cxn_i64_len(${p});') }
			else { g.b.writeln('  ${ln} += (${p}) ? 4 : 5;') }
		}
	}
	g.b.writeln('  ${r} = (cxs*)cxn_alloc(ctx, (int64_t)sizeof(cxs) + ${ln}); if (!${r}) return 1;')
	g.b.writeln('  { uint8_t* d_ = (uint8_t*)(${r} + 1); int64_t o_ = 0;')
	for j, p in parts {
		match kinds[j] {
			`s` { g.b.writeln('    if (${p}->n) { memcpy(d_ + o_, ${p}->p, (size_t)${p}->n); o_ += ${p}->n; }') }
			`i` { g.b.writeln('    o_ += cxn_i64_put(d_ + o_, ${p});') }
			else { g.b.writeln('    if (${p}) { memcpy(d_ + o_, "true", 4); o_ += 4; } else { memcpy(d_ + o_, "false", 5); o_ += 5; }') }
		}
	}
	g.b.writeln('    ${r}->n = ${ln}; ${r}->p = d_; }')
	return r, nty(.str)
}

// NArmTest is how a [case] pattern meets a native scrutinee: decided by the
// scrutinee's shape alone (a hit or a miss before the program runs), or by
// one comparison at run time (cmp: the C condition).
enum NArmTest {
	hit
	miss
	cmp
	refuse
}

// native_type_test_hit decides a `$x::T` / `_::T` type test on a native shape
// (cx-private#1960): a native value is exactly one scalar kind, so the test is
// the shape's — the walker's value_matches_type on a value of that kind. Only
// the plain kind names are decided here; any other type expression refuses.
fn native_type_test_hit(t &NTy, typ string) ?bool {
	tt := typ.trim_space()
	if tt == '' || tt == 'any' {
		return true
	}
	if tt !in ['int', 'float', 'string', 'bool'] || !(t.scalar() || t.k == .str) {
		return none
	}
	return match t.k {
		.i64_ { tt == 'int' }
		.f64_ { tt == 'float' }
		.bool_ { tt == 'bool' }
		.str { tt == 'string' }
		else { false }
	}
}

// arm_test answers how ARM's pattern meets the scrutinee E of shape T, and
// the C condition when it is a run-time comparison: structural_match's own
// rules (matcher.v) on the native kinds — `_` and a plain binder hit, a type
// test is the shape's, a scalar literal of the scrutinee's kind compares by
// value (a string by its bytes) and of another kind misses; a path or rest
// binder misses; every other pattern refuses the def.
fn (mut g NGen) arm_test(arm CArm, e string, t &NTy) (NArmTest, string) {
	pat := arm.pat
	match pat {
		cx.ProgramCall {
			if pat.name == '_' && pat.args().len == 0 {
				return NArmTest.hit, ''
			}
			return NArmTest.refuse, ''
		}
		cx.ProgramBinding {
			if pat.path().len > 0 || pat.is_rest() {
				return NArmTest.miss, ''
			}
			hit := native_type_test_hit(t, pat.type_test()) or { return NArmTest.refuse, '' }
			return if hit { NArmTest.hit } else { NArmTest.miss }, ''
		}
		cx.ProgramLiteral {
			match pat.kind {
				.int_lit {
					if t.k != .i64_ {
						return if t.scalar() || t.k == .str { NArmTest.miss } else { NArmTest.refuse }, ''
					}
					lit := if pat.int_val() == eval_i64_min {
						'(-9223372036854775807LL - 1)'
					} else {
						'((int64_t)${pat.int_val()}LL)'
					}
					return NArmTest.cmp, '(${e}) == ${lit}'
				}
				.float_lit {
					if t.k != .f64_ {
						return if t.scalar() || t.k == .str { NArmTest.miss } else { NArmTest.refuse }, ''
					}
					return NArmTest.cmp, '(${e}) == cxn_f(0x${math.f64_bits(pat.flt_val()):016x}ULL)'
				}
				.bool_lit {
					if t.k != .bool_ {
						return if t.scalar() || t.k == .str {
							NArmTest.miss
						} else {
							NArmTest.refuse
						}, ''
					}
					return NArmTest.cmp, if pat.bool_val() {
						'(${e})'
					} else {
						'!(${e})'
					}
				}
				.string_lit {
					if t.k != .str {
						return if t.scalar() { NArmTest.miss } else { NArmTest.refuse }, ''
					}
					l, _ := g.str_lit(pat.str_val())
					return NArmTest.cmp, '((${e})->n == ${l}->n && ((${e})->n == 0 || memcmp((${e})->p, ${l}->p, (size_t)(${e})->n) == 0))'
				}
				else {
					return NArmTest.refuse, ''
				}
			}
		}
		else {
			return NArmTest.refuse, ''
		}
	}
}

// gen_match is a [?match] over a native scrutinee (cx-private#1960, DIVERGE-1:
// k-nucleotide's `[?match $job [case _::int …] [else …]]` on a string job was
// refused as `match_ on s`). The scrutinee is read once; each [case] is decided
// by its shape or compared at run time (arm_test), in order, the first hit's
// body answering; a binder takes the scrutinee in its slot. No arm hit and no
// [else]: the call leaves for the compiled tree (return 1), whose walker
// answers the no-match refusal. With the #1139 differ hook armed (the compiled
// tree's match_fastpath_off bail) the def stays off the native backend.
fn (mut g NGen) gen_match(n &CN) (string, &NTy) {
	if !isnil(g.host) && match_fastpath_off(*g.host) {
		g.why = 'match_ with the #1139 fast path off'
		return g.fail()
	}
	if n.kids.len != n.c.arms.len + 1 + n.slot {
		g.why = 'match_ of ${n.c.arms.len} arms and ${n.kids.len} kids'
		return g.fail()
	}
	v, t := g.gen(n.kids[0])
	coll := t.k == .tree || (t.k == .arr && t.array)
	if !g.ok || t.k == .never || !(t.scalar() || t.k == .str || coll) {
		if g.ok && g.why == '' {
			g.why = 'match_ on ${t.key()}'
		}
		return g.fail()
	}
	sv := g.t(t)
	g.b.writeln('  ${sv} = ${v};')
	// the answer's variable, declared once every arm's shape is known
	g.tmp++
	r := 't${g.tmp}'
	saved := g.st.clone()
	mut rt := nty(.never)
	mut opened := 0
	mut closed_by_hit := false
	for ai, arm in n.c.arms {
		mut test, mut cond := NArmTest.refuse, ''
		if coll {
			// an array pattern of N plain binders over an array or a tree
			// (structural_match_seq's closed arity: exactly N items, item j in
			// its binder's slot), `_` or a plain binder; anything else refuses
			if arm.arr_n >= 0 {
				test, cond = NArmTest.cmp, '(${sv})->n == ${arm.arr_n}'
			} else {
				pat0 := arm.pat
				if pat0 is cx.ProgramCall && pat0.name == '_' && pat0.args().len == 0 {
					test = .hit
				} else if pat0 is cx.ProgramBinding && pat0.path().len == 0 && !pat0.is_rest()
					&& pat0.type_test() == '' {
					test = .hit
				}
			}
		} else {
			test, cond = g.arm_test(arm, sv, t)
		}
		if test == .refuse {
			if g.why == '' {
				g.why = 'match_ on ${t.key()}: [case] ${ai + 1} pattern ${arm.pat.type_name()}'
			}
			return g.fail()
		}
		if test == .miss {
			continue
		}
		g.b.writeln(if test == .cmp { '  if (${cond}) {' } else { '  {' })
		pat := arm.pat
		if coll && arm.arr_n >= 0 {
			et := if t.k == .tree { nty(.tree) } else { t.elem }
			for j, sl in arm.arr_slots {
				if sl >= 0 {
					g.write_slot(sl, et, dec('(${sv})->d[${j}]', et))
				}
			}
		} else if pat is cx.ProgramBinding && pat.name != '_' {
			bi := arm.names.index(pat.name)
			if bi < 0 {
				return g.fail()
			}
			g.write_slot(arm.slots[bi], t, sv)
		}
		b, tb := g.gen(n.kids[1 + ai])
		if !g.ok {
			return g.fail()
		}
		if tb.k != .never {
			if rt.k != .never && !ty_eq(rt, tb) {
				return g.fail()
			}
			rt = tb
			g.b.writeln('  ${r} = ${b};')
		}
		g.st = saved.clone()
		if test == .hit {
			g.b.writeln('  }')
			closed_by_hit = true
			break
		}
		g.b.writeln('  } else {')
		opened++
	}
	if !closed_by_hit {
		if n.slot == 1 {
			b, tb := g.gen(n.kids[n.kids.len - 1])
			if !g.ok {
				return g.fail()
			}
			if tb.k != .never {
				if rt.k != .never && !ty_eq(rt, tb) {
					return g.fail()
				}
				rt = tb
				g.b.writeln('  ${r} = ${b};')
			}
		} else {
			// no arm hit: the compiled tree, and so the walker's no-match refusal
			g.b.writeln('  return 1;')
		}
	}
	for _ in 0 .. opened {
		g.b.write_string('  }')
	}
	g.b.writeln('')
	g.st = saved.clone()
	if rt.k == .never {
		return '0', nty(.never)
	}
	g.tdecl << '  ${ctype(rt)} ${r} = 0;'
	return r, rt
}

// gen_free reads a name the def does not bind: the defining scope's binding,
// passed to the function after its arguments (read at every call, as the
// compiled tree reads it).
fn (mut g NGen) gen_free(name string) (string, &NTy) {
	if abs := g.lcap[name] {
		// a name an inlined [?fn] body captured (census item J): the slot of
		// the body it was written in
		t := g.st[abs] or { return g.fail() }
		v := 'v${abs}_${t.suffix()}'
		return if t.ptr() { '((${ctype(t)})${v})' } else { v }, t
	}
	key := '${u64(voidptr(g.ds))}:${name}'
	if s := g.fslot[key] {
		mut fi := 0
		for i, fr in g.frees {
			if fr.name == name && voidptr(fr.ds) == voidptr(g.ds) {
				fi = i
			}
		}
		t := g.ftys[fi]
		return if t.ptr() { '((${ctype(t)})v${s}_p)' } else { 'v${s}_${t.suffix()}' }, t
	}
	mut from_cap := false
	mut from_frame := false
	mut v := cx.Node{}
	if g.depth == 0 && !isnil(g.host) {
		// a hosted run's name: the evaluating frame, then the scope (one
		// NFree reads both at every call, as CRun.free_read does)
		if fv := g.host.bind_get(name) {
			v = fv
		} else {
			v = native_free_value(g.ds, name) or { return g.fail() }
		}
		from_frame = true
	}
	if !from_frame && g.depth == 0 && !isnil(g.cap) {
		pv := unsafe { g.cap.value_ptr(name) }
		if !isnil(pv) {
			v = unsafe { *pv }
			from_cap = true
		}
	}
	if !from_cap && !from_frame {
		v = native_free_value(g.ds, name) or { return g.fail() }
	}
	t := native_ty(v, 0) or { return g.fail() }
	s := g.nslots
	g.nslots++
	g.fslot[key] = s
	if t.k == .i64_ && !from_cap && !from_frame && v.is_scalar_node() && v.scalar_kind() == .int_type {
		g.fnote['v${s}_i'] = v.int_value()
	}
	g.frees << NFree{
		ds:    unsafe { g.ds }
		name:  name
		cap:   from_cap
		frame: from_frame
	}
	g.ftys << t
	return if t.ptr() { '((${ctype(t)})v${s}_p)' } else { 'v${s}_${t.suffix()}' }, t
}

// gen_held generates N, a value the walker holds as an item (NGen.hold)
fn (mut g NGen) gen_held(n &CN) (string, &NTy) {
	g.hold++
	shn := g.hnode
	g.hnode = voidptr(n)
	v, t := g.gen(n)
	g.hnode = shn
	g.hold--
	return v, t
}

// gen_seq_item is one item of a `(…)` literal (cx-private#2046, k-nucleotide's
// frequency-table: `($m, [/ [* 100 $count] $total])` handed to str:format): an
// int / int division there is the evaluator's own '/' (eval_operator_element)
// with its answer an opaque number — the quotient when exact, else the float
// the walker answers (`[/ 200 3]` is 6.666666666666667e1) — where gen_op's
// native '/' takes only the exact quotient and leaves the call to the
// compiled tree on any other. The opaque item makes the literal the sequence
// the evaluator builds (gen_node's mixed items, cx-private#1975). Any other
// item is gen's.
@[noinline]
fn (mut g NGen) gen_seq_item(n &CN) (string, &NTy) {
	if !isnil(n) && n.k == .op && n.name == '/' && n.kids.len == 2 {
		sp := g.snap()
		a, ta := g.gen(n.kids[0])
		b, tb := g.gen(n.kids[1])
		if g.ok && ta.k == .i64_ && tb.k == .i64_ {
			x := g.t(ta)
			y := g.t(tb)
			g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
			return g.gen_host_vals([x, y], [ta, tb], NHost{
				op:  '/'
				tys: [ta, tb]
				rt:  nty_num()
			})
		}
		g.undo(sp)
	}
	return g.gen(n)
}

// native_op_owns: NHost.own for an operator site over N's two kids — each
// kid's value is a fresh arithmetic answer no name holds (compiled_owns), so
// the owned limb lane may build in its buffer
@[inline]
fn native_op_owns(n &CN) []bool {
	return native_op_owns_kids(n.kids)
}

fn native_op_owns_kids(kids []&CN) []bool {
	mut own := []bool{cap: kids.len}
	for k in kids {
		own << (!isnil(k) && compiled_owns(k))
	}
	return own
}

fn (mut g NGen) gen_op(n &CN) (string, &NTy) {
	if n.kids.len > 2 {
		return g.gen_nary(n)
	}
	if (n.name == '+' || n.name == '-') && cn_has_product(n) {
		// a product written as an operand: the fused fold (fused_arith.v);
		// operands of another kind take the paths below, the product
		// generated as the value it is
		sp := g.snap()
		fr, ft := g.gen_nary(n)
		if g.ok {
			return fr, ft
		}
		g.undo(sp)
		g.ok = true
	}
	if n.kids.len != 2 {
		return g.fail()
	}
	a, ta := g.gen(n.kids[0])
	b, tb := g.gen(n.kids[1])
	if !g.ok || ta.k == .never || tb.k == .never {
		return g.fail()
	}
	if (n.name == '=' || n.name == '!=') && ta.atom != '' && tb.atom != '' {
		// two known keywords (NTy.atom: cb-cell's [= $k :string] over a
		// native shape's kind, cx-private#2047): the evaluator's own operator
		// answers here, once — a constant the [?if] over it reads (bconst)
		an := cx.mk_scalar(.atom_type, cx.sv_string(ta.atom))
		bn := cx.mk_scalar(.atom_type, cx.sv_string(tb.atom))
		if res := eval_operator_element(n.name, [an, bn]) {
			if res.is_scalar_node() && res.scalar_node().data_type == cx.ScalarType.bool_type
				&& res.scalar_node().value.is_bool() {
				bv := res.scalar_node().value.bool_value()
				r := g.t(nty(.bool_))
				g.b.writeln('  ${r} = ${if bv { 1 } else { 0 }};')
				return r, &NTy{
					k:      .bool_
					bconst: if bv { u8(2) } else { u8(1) }
				}
			}
		}
	}
	if ta.k == .str && tb.k == .str && (n.name == '=' || n.name == '!=') {
		// two strings: nodes_equal, the compiled tree's answer — equal bytes
		// (k-nucleotide's `[where [= $m $s]]` over its k-mers was refused
		// once array:windows was native, cx-private#1961)
		x := g.t(nty(.str))
		y := g.t(nty(.str))
		r := g.t(nty(.bool_))
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		g.b.writeln('  ${r} = (${x}->n == ${y}->n && (${x}->n == 0 || memcmp(${x}->p, ${y}->p, (size_t)${x}->n) == 0));')
		if n.name == '!=' {
			g.b.writeln('  ${r} = !${r};')
		}
		return r, nty(.bool_)
	}
	if ta.k == .str && tb.k == .str && n.name in ['<', '<=', '>', '>='] {
		// two strings ordered by their bytes, a shorter prefix first — the
		// evaluator's code-point order of two strings (node_compare's string
		// arm; cx-core-code#270: q01's [where [<= $l.l_shipdate "1998-09-02"]])
		x := g.t(nty(.str))
		y := g.t(nty(.str))
		r := g.t(nty(.bool_))
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		g.b.writeln('  { int64_t m_ = ${x}->n < ${y}->n ? ${x}->n : ${y}->n; int c_ = m_ ? memcmp(${x}->p, ${y}->p, (size_t)m_) : 0; if (!c_) c_ = ${x}->n < ${y}->n ? -1 : (${x}->n > ${y}->n ? 1 : 0); ${r} = c_ ${n.name} 0; }')
		return r, nty(.bool_)
	}
	if (n.name == '=' || n.name == '!=') && (!ta.scalar() || !tb.scalar()) {
		// cx-private#1973: = / != over a record, an opaque value, a
		// collection or a string beside a scalar — the evaluator's own
		// operator (eval_operator_element, the compiled tree's
		// compiled_operator over non-scalar operands), its answer a bool
		x := g.t(ta)
		y := g.t(tb)
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		return g.gen_host_vals([x, y], [ta, tb], NHost{
			op:  n.name
			tys: [ta, tb]
			rt:  nty(.bool_)
		})
	}
	if n.name in ['+', '-', '*', '/', '<', '<=', '>', '>='] && ta.k == .opq && tb.k == .opq
		&& !ta.errv && !tb.errv && (ta.num || tb.num) {
		// cx-private#2046 item I: two opaque numbers (bigints) — the
		// evaluator's own operator, its answer an opaque number (a
		// comparison's a bool)
		x := g.t(ta)
		y := g.t(tb)
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		if n.name in ['+', '-', '*'] {
			g.b.writeln('  /* cxn bop */')
		}
		return g.gen_host_vals([x, y], [ta, tb], NHost{
			op:  n.name
			own: g.op_owns_kids(n.kids)
			tys: [ta, tb]
			rt:  if n.name in ['<', '<=', '>', '>='] { nty(.bool_) } else { nty_num() }
		})
	}
	if n.name in ['+', '-', '*', '/', '<', '<=', '>', '>='] && ta.k == .opq && tb.k == .opq
		&& !ta.errv && !tb.errv && !ta.merr && !tb.merr {
		// two opaque operands, neither a bigint (cx-private#2047, TPC-H q14's
		// [/ $promo $total]: two [$sum]s of comprehension answers the
		// columnar engine made) — the evaluator's own operator, as for two
		// opaque numbers above; its answer read opaque (a float, an int, a
		// decimal: whatever the operands' kinds make), a comparison's a bool
		x := g.t(ta)
		y := g.t(tb)
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		return g.gen_host_vals([x, y], [ta, tb], NHost{
			op:  n.name
			tys: [ta, tb]
			rt:  if n.name in ['<', '<=', '>', '>='] { nty(.bool_) } else { nty(.opq) }
		})
	}
	if n.name in ['+', '-', '*', '/', '<', '<=', '>', '>=']
		&& ((ta.k == .opq && !ta.errv && (tb.k == .i64_ || tb.k == .f64_))
		|| (tb.k == .opq && !tb.errv && (ta.k == .i64_ || ta.k == .f64_))) {
		// cx-private#1993: an opaque operand beside an int or a float — the
		// evaluator's own operator (eval_operator_element, the compiled
		// tree's compiled_operator), its answer read in the native operand's
		// kind (a comparison's a bool); an answer of another kind (an opaque
		// float beside an int) leaves the call to the compiled tree
		nk := if ta.k == .opq { tb.k } else { ta.k }
		// an opaque number's (a bigint's) answer stays an opaque number
		on := (ta.k == .opq && ta.num) || (tb.k == .opq && tb.num)
		rt := if n.name in ['<', '<=', '>', '>='] {
			nty(.bool_)
		} else if on {
			nty_num()
		} else {
			nty(nk)
		}
		x := g.t(ta)
		y := g.t(tb)
		g.b.writeln('  ${x} = ${a}; ${y} = ${b};')
		if on && n.name in ['+', '-', '*'] {
			g.b.writeln('  /* cxn bop */')
		}
		// beside an int, an arithmetic answer's kind is the opaque
		// operand's (an opaque float's sum or mean is a float): read in the
		// int kind it may leave the run (NHost.kleave); in the unit's
		// opaque-read generation it is read opaque, and never leaves
		kl := !on && nk == .i64_ && n.name in ['+', '-', '*', '/']
		return g.gen_host_vals([x, y], [ta, tb], NHost{
			op:     n.name
			own:    if on { g.op_owns_kids(n.kids) } else { []bool{} }
			tys:    [ta, tb]
			rt:     if kl && g.opq_hosts && !g_native_gen_nokleave { nty(.opq) } else { rt }
			kleave: kl && !g.opq_hosts
		})
	}
	if !ta.scalar() || !tb.scalar() {
		return g.fail()
	}
	if ta.k == .bool_ || tb.k == .bool_ {
		if (n.name == '=' || n.name == '!=') && ta.k == .bool_ && tb.k == .bool_ {
			r := g.t(nty(.bool_))
			op := if n.name == '=' { '==' } else { '!=' }
			g.b.writeln('  ${r} = (${a}) ${op} (${b});')
			return r, nty(.bool_)
		}
		return g.fail()
	}
	match n.name {
		'+', '-', '*' {
			if ta.k == .i64_ && tb.k == .i64_ {
				bi := match n.name {
					'+' { 'add' }
					'-' { 'sub' }
					else { 'mul' }
				}
				r := g.t(nty(.i64_))
				g.b.writeln('  if (cxn_${bi}_ovf(${a}, ${b}, &${r})) return 1;')
				return r, nty(.i64_)
			}
			x := widen(a, ta)
			y := widen(b, tb)
			// from the first operand: no identity add (fused_arith.v)
			expr := match n.name {
				'+' { '${x} + ${y}' }
				'-' { '${x} - ${y}' }
				else { '${x} * ${y}' }
			}
			r := g.t(nty(.f64_))
			g.b.writeln('  ${r} = ${expr};')
			return r, nty(.f64_)
		}
		'/' {
			if ta.k == .i64_ && tb.k == .i64_ {
				// the quotient when exact; the float answer is another
				// kind — the compiled tree answers it
				r := g.t(nty(.i64_))
				g.b.writeln('  if (${b} == 0 || (${a} == (-9223372036854775807LL - 1) && ${b} == -1) || (${a}) % (${b}) != 0) return 1;')
				g.b.writeln('  ${r} = (${a}) / (${b});')
				return r, nty(.i64_)
			}
			y := widen(b, tb)
			r := g.t(nty(.f64_))
			g.b.writeln('  if (${y} == 0) return 1;')
			g.b.writeln('  ${r} = ${widen(a, ta)} / ${y};')
			return r, nty(.f64_)
		}
		'<', '<=', '>', '>=', '=', '!=' {
			if ta.k != tb.k {
				// an int against a float compares by exact value on the
				// walker's general path
				return g.fail()
			}
			op := if n.name == '=' { '==' } else { n.name }
			r := g.t(nty(.bool_))
			g.b.writeln('  ${r} = (${a}) ${op} (${b});')
			return r, nty(.bool_)
		}
		else {
			return g.fail()
		}
	}
}

// gen_nary is exec_nary: every operand an int → the checked i64 fold, any
// float → the f64 fold from the first operand, in order, a product written
// as an operand of + / - fused into its step as ONE __builtin_fma
// (fused_arith.v: the unit is compiled with -ffp-contract=off, so the C
// compiler neither adds a fusion nor drops this one).
fn (mut g NGen) gen_nary(n &CN) (string, &NTy) {
	if n.name !in ['+', '-', '*'] {
		return g.fail()
	}
	fusing := n.name != '*'
	mut vs := []string{}
	mut ts := []&NTy{}
	mut pa := []string{}
	mut pb := []string{}
	mut any_f := false
	for kid in n.kids {
		if fusing && cn_product(kid) {
			v, t, a, b := g.gen_product(kid)
			if !g.ok {
				return g.fail()
			}
			if t.k == .f64_ {
				any_f = true
			}
			vs << v
			ts << t
			pa << a
			pb << b
			continue
		}
		v, t := g.gen(kid)
		if !g.ok || (t.k != .i64_ && t.k != .f64_) {
			return g.fail()
		}
		if t.k == .f64_ {
			any_f = true
		}
		vs << v
		ts << t
		pa << ''
		pb << ''
	}
	if any_f {
		r := g.t(nty(.f64_))
		g.b.writeln('  ${r} = ${widen(vs[0], ts[0])};')
		mut on := pa[0] != ''
		for i := 1; i < vs.len; i++ {
			x := widen(vs[i], ts[i])
			if pa[i] != '' {
				// the later product fuses into the value so far
				if n.name == '-' {
					g.b.writeln('  ${r} = __builtin_fma(-(${pa[i]}), ${pb[i]}, ${r});')
				} else {
					g.b.writeln('  ${r} = __builtin_fma(${pa[i]}, ${pb[i]}, ${r});')
				}
				on = false
			} else if on {
				// the first operand's product fuses with this operand
				if n.name == '-' {
					g.b.writeln('  ${r} = __builtin_fma(${pa[0]}, ${pb[0]}, -(${x}));')
				} else {
					g.b.writeln('  ${r} = __builtin_fma(${pa[0]}, ${pb[0]}, ${x});')
				}
				on = false
			} else if n.name == '-' {
				g.b.writeln('  ${r} = ${r} - ${x};')
			} else if n.name == '*' {
				g.b.writeln('  ${r} = ${r} * ${x};')
			} else {
				g.b.writeln('  ${r} = ${r} + ${x};')
			}
		}
		return r, nty(.f64_)
	}
	bi := match n.name {
		'+' { 'add' }
		'-' { 'sub' }
		else { 'mul' }
	}
	r := g.t(nty(.i64_))
	g.b.writeln('  ${r} = ${vs[0]};')
	for i := 1; i < vs.len; i++ {
		g.b.writeln('  if (cxn_${bi}_ovf(${r}, ${vs[i]}, &${r})) return 1;')
	}
	return r, nty(.i64_)
}

// gen_product generates a product written as an operand of + / -: its own
// value (gen_nary's for the product) and, for a float product, its fused
// factors as C temporaries — the prefix folded from the first factor and
// the last factor (fused_arith.v); '' for an int product.
fn (mut g NGen) gen_product(n &CN) (string, &NTy, string, string) {
	mut vs := []string{}
	mut ts := []&NTy{}
	mut any_f := false
	for kid in n.kids {
		v, t := g.gen(kid)
		if !g.ok || (t.k != .i64_ && t.k != .f64_) {
			e, et := g.fail()
			return e, et, '', ''
		}
		if t.k == .f64_ {
			any_f = true
		}
		vs << v
		ts << t
	}
	if !any_f {
		r := g.t(nty(.i64_))
		g.b.writeln('  ${r} = ${vs[0]};')
		for i := 1; i < vs.len; i++ {
			g.b.writeln('  if (__builtin_mul_overflow(${r}, ${vs[i]}, &${r})) return 1;')
		}
		return r, nty(.i64_), '', ''
	}
	a := g.t(nty(.f64_))
	g.b.writeln('  ${a} = ${widen(vs[0], ts[0])};')
	for i := 1; i < vs.len - 1; i++ {
		g.b.writeln('  ${a} = ${a} * ${widen(vs[i], ts[i])};')
	}
	b := g.t(nty(.f64_))
	g.b.writeln('  ${b} = ${widen(vs[vs.len - 1], ts[vs.len - 1])};')
	v := g.t(nty(.f64_))
	g.b.writeln('  ${v} = ${a} * ${b};')
	return v, nty(.f64_), a, b
}

// native_jfat_host answers a 'jfat' site: K = [PRE, RX, S, SEP, SUF] — the
// join and find-all-text defs resolved in the site's scope must be the ones
// the fused join answers for (join_find_all_text_answers, as the compiled
// tree checks before exec_join_find_all_text), PRE and SUF strings; then the
// matches' texts joined by SEP between PRE and SUF in one buffer
// (re_join_find_all_text_call). none leaves the call to the compiled tree.
fn native_jfat_host(h NHost, k []cx.Node, mut hc NHostCtx) ?cx.Node {
	if isnil(h.ds) {
		return none
	}
	pj := scope_closure_ptr(h.ds, h.name)
	pf := scope_closure_ptr(h.ds, h.jname)
	if isnil(pj) || isnil(pf) {
		return none
	}
	mut env := unsafe { *hc.env }
	if !join_find_all_text_answers(pj, pf, []string{}, []string{}, mut env) {
		return none
	}
	pre := fstr_text(k[0]) or { return none }
	suf := fstr_text(k[4]) or { return none }
	jw := env.join_want
	env.join_want = false
	res := re_join_find_all_text_call(k[1], k[2], k[3], pre, suf, mut env) or {
		env.join_want = jw
		env.join_fresh = unsafe { nil }
		return none
	}
	env.join_want = jw
	return res
}

// native_fstr_name names the 'bfn' host site of a translate over a reverse over
// a replace written in place (gen_fstr): no builtin has the name — the site
// answers by native_fstr_host.
const native_fstr_name = 'str-translate+reverse+replace'

// native_fstr_left: an answer of one of the three verbs that leaves the site
// to the compiled tree, as each verb's own 'bfn' site leaves on it
fn native_fstr_left(v cx.Node) bool {
	return (v.is_element() && is_err_value(v)) || is_absence_node(v) || v.is_iterator_node()
		|| v.is_lazy_record()
}

// native_fstr_host answers a native_fstr_name site: K = [S, RF, RT, FROM, TO]
// of `[$str:translate [$str:reverse [$str:replace S RF RT]] FROM TO]`. Plain
// strings whose replaced text is ASCII without a CR, FROM and TO ASCII of one
// length: the replace's new text reversed and translated in its own buffer
// (str_fstr_revtr, as the compiled tree's exec_fstr_translate) — the three
// verbs' sites each answered a new text, three 1 MiB texts a chunk of
// reverse-complement's streaming port
// (https://github.com/cx-home/cx-private/issues/2052). Any other operands:
// the three builtins called in order, as their own sites call them; none (an
// err, an absence) leaves the call to the compiled tree.
fn native_fstr_host(k []cx.Node, mut env MatchEnv) ?cx.Node {
	if k.len != 5 {
		return none
	}
	if fstr_strings_linked() {
		if s0 := fstr_text(k[0]) {
			rf := fstr_text(k[1]) or { '' }
			from := fstr_text(k[3]) or { '' }
			if rf.len > 0 && from.len > 0 {
				if rt := fstr_text(k[2]) {
					if to := fstr_text(k[4]) {
						if from.len == to.len && ascii7(from) && ascii7(to) {
							if r := str_fstr_revtr(s0, rf, rt, from, to) {
								return s_str(r)
							}
						}
					}
				}
			}
		}
	}
	v1 := dispatch_call_fallback('str-replace', [k[0], k[1], k[2]], mut env) or { return none }
	if native_fstr_left(v1) {
		return none
	}
	v2 := dispatch_call_fallback('str-reverse', [v1], mut env) or { return none }
	if native_fstr_left(v2) {
		return none
	}
	return dispatch_call_fallback('str-translate', [v2, k[3], k[4]], mut env)
}

// native_wjoin_tag starts the NHost.jname of an 'eff' site that is a write of joined
// chunks written in place (gen_wjoin): `wjoin|<slice def>|<chunks def>|<join def>`,
// the slice's name empty when the chunks read the translated text whole.
const native_wjoin_tag = 'wjoin|'

// native_wjoin_call: the def NAME of the site's scope called over NODES as a host site
// of its own calls it (compiled_call_closure); none on a raise, an err or — where the
// answer is read as a string (not SEQ: the chunks' pieces, which may be none) — an absence
fn native_wjoin_call(h &NHost, name string, nodes []cx.Node, seq bool, mut env MatchEnv) ?cx.Node {
	if isnil(h.ds) {
		return none
	}
	p := scope_closure_ptr(h.ds, name)
	if isnil(p) {
		return none
	}
	r := compiled_call_closure(p, nodes, mut env) or { return none }
	if (r.is_element() && is_err_value(r)) || (!seq && is_absence_node(r)) {
		return none
	}
	return r
}

// native_wjoin_own makes the texts of a native_wjoin_tag site in blocks of the write's
// own (wj_texts, the walker's fused write's work): S the replace's text, OPS = [RF, RT,
// FROM, TO, (START, END,) K, SEP] as nodes. false: an operand the fused texts do not take.
fn native_wjoin_own(kind u8, sn cx.Node, ops []cx.Node, mut own WjOwn) bool {
	s0 := fstr_text(sn) or { return false }
	rf := fstr_text(ops[0]) or { return false }
	rt := fstr_text(ops[1]) or { return false }
	from := fstr_text(ops[2]) or { return false }
	to := fstr_text(ops[3]) or { return false }
	mut start := i64(0)
	mut end := i64(0)
	mut ki := 4
	if kind == 3 {
		start = wj_int(ops[4]) or { return false }
		end = wj_int(ops[5]) or { return false }
		ki = 6
	}
	k := wj_int(ops[ki]) or { return false }
	sep := fstr_text(ops[ki + 1]) or { return false }
	return wj_texts(kind, s0, rf, rt, from, to, start, end, k, sep, mut own)
}

// native_wjoin_nodes answers the two arguments of the write at a native_wjoin_tag site
// (https://github.com/cx-home/cx-private/issues/2052; ARGS = [OUT, S, RF, RT, FROM, TO,
// (START, END,) K, SEP] of `[$io:write-string OUT [$str:join [$str:chunks <the translate
// over reverse over replace of S, or its slice> K] SEP]]`): OUT and the joined text — made
// with the translated text in blocks of the write's own (true: OWN holds them, kept after
// the write answers, as the walker's eval_write_join keeps them) when the write's def is
// the io module's forwarder and the operands are ones the fused texts take; any other
// operands: the texts the calls' own sites make — the translate over reverse over replace
// as its fused site (native_fstr_host), then the slice, the chunks and the join defs
// called in order (false). none — the site leaves for the compiled tree, nothing written —
// where one of those calls would leave (an err, an absence, a raise).
fn native_wjoin_nodes(mut hc NHostCtx, h &NHost, args &u64, mut own WjOwn) ?([]cx.Node, bool) {
	names := h.jname.split('|')
	n := h.tys.len
	if names.len != 4 || (n != 8 && n != 10) {
		return none
	}
	kind := if n == 10 { u8(3) } else { u8(2) }
	outn := hc.ni.from_native(unsafe { args[0] }, h.tys[0])
	// the chunk the def was given is its own node; a text native code built is read back
	sn := hc.ni.given_of(unsafe { args[1] }) or { hc.ni.from_native(unsafe { args[1] }, h.tys[1]) }
	mut ops := []cx.Node{cap: n - 2}
	for i in 2 .. n {
		ops << hc.ni.from_native(unsafe { args[i] }, h.tys[i])
	}
	clp := native_site_closure(h)
	if write_join_on && !isnil(clp) && !clp.has_effects && clp.builtin_name == ''
		&& clp.fwd_native() == 'io-write-string' && clp.partial_target().len == 0
		&& clp.operator_head() == '' {
		if native_wjoin_own(kind, sn, ops, mut own) {
			if native_trace {
				native_tr('cx-native: a write of joined chunks in place, its texts in kept blocks')
			}
			return [outn, s_str(own.joined)], true
		}
		// a block already taken goes back for a later write (wj_make's note)
		wj_keep(own)
		own.joined = ''
		own.made = ''
		own.joined_cap = 0
		own.made_cap = 0
		own.again = 0
	}
	mut env := unsafe { *hc.env }
	mut v := native_fstr_host([sn, ops[0], ops[1], ops[2], ops[3]], mut env) or { return none }
	if native_fstr_left(v) {
		return none
	}
	mut ki := 4
	if kind == 3 {
		v = native_wjoin_call(h, names[1], [v, ops[4], ops[5]], false, mut env) or { return none }
		ki = 6
	}
	v = native_wjoin_call(h, names[2], [v, ops[ki]], true, mut env) or { return none }
	v = native_wjoin_call(h, names[3], [v, ops[ki + 1]], false, mut env) or { return none }
	return [outn, v], false
}

// gen_wjoin: N is `[$io:write-string OUT [$str:join [$str:chunks X K] SEP]]` — the io
// module's write forwarder (CLP) over a join of chunks written in place, X the translate
// over reverse over replace of S or a slice of it, every operand a name or a literal of
// its shape (OUT opaque, the texts strings, the bounds and K ints — or opaque, read back
// at the site): the operands read in the calls' order, then ONE 'eff' host site of the write (NHost.jname native_wjoin_tag,
// native_wjoin_nodes) that makes the translated and the joined text in blocks it keeps for
// the next write — the walker's fused write (fused_write_join.v) for a def that builds
// native: reverse-complement's `lines` made four texts of a chunk's size a write at four
// sites (https://github.com/cx-home/cx-private/issues/2052). Answers false, the generated
// text taken back, for any other shape; the caller then generates the calls as before.
fn (mut g NGen) gen_wjoin(n &CN, clp &Closure, rt &NTy) (bool, string, &NTy) {
	if n.c.keys.len != 0 || isnil(g.ds) || clp.has_effects || clp.builtin_name != ''
		|| clp.fwd_native() != 'io-write-string' || clp.partial_target().len > 0
		|| clp.operator_head() != '' || n_shadowed(clp.defining_scope, 'io-write-string') {
		return false, '', nty(.never)
	}
	j := n.kids[1]
	if !g.fstr_fwd(j, 'str-join', 2) {
		return false, '', nty(.never)
	}
	ch := j.kids[0]
	if !g.fstr_fwd(ch, 'str-chunks', 2) {
		return false, '', nty(.never)
	}
	x := ch.kids[0]
	sl := g.fstr_fwd(x, 'str-slice', 3)
	t := if sl { x.kids[0] } else { x }
	if t.k != .call_d || t.c.keys.len != 0 || t.kids.len != 3
		|| t.name in g.ds.bindings || (!isnil(g.cap) && t.name in *g.cap) {
		return false, '', nty(.never)
	}
	tclp := scope_closure_ptr(g.ds, t.name)
	if isnil(tclp) {
		return false, '', nty(.never)
	}
	if tclp.declared_impure || tclp.has_effects || tclp.is_idempotent || tclp.is_memo
		|| tclp.captured_len() != 0 || closure_forward_target_of(tclp, true) != 'str-translate'
		|| n_shadowed(tclp.defining_scope, 'str-translate') {
		return false, '', nty(.never)
	}
	un := t.kids[0]
	if un.kids.len != 1 || !g.fstr_fwd(un, 'str-reverse', 1) {
		return false, '', nty(.never)
	}
	rn := un.kids[0]
	if !g.fstr_fwd(rn, 'str-replace', 3) {
		return false, '', nty(.never)
	}
	mut kids := [n.kids[0], rn.kids[0], rn.kids[1], rn.kids[2], t.kids[1], t.kids[2]]
	mut want := [NK.opq, .str, .str, .str, .str, .str]
	if sl {
		kids << x.kids[1]
		kids << x.kids[2]
		want << NK.i64_
		want << NK.i64_
	}
	kids << ch.kids[1]
	kids << j.kids[1]
	want << NK.i64_
	want << NK.str
	for kid in kids {
		if isnil(kid) || kid.k !in [CK.lit, .local, .free] {
			return false, '', nty(.never)
		}
	}
	sp := g.snap()
	nf, nc := g.neff, g.ncatch
	for nm in [t.name, un.name, rn.name, ch.name, j.name] {
		g.host_name(nm)
	}
	if sl {
		g.host_name(x.name)
	}
	mut tv := []string{}
	mut tys := []&NTy{}
	for i, kid in kids {
		if !g.ok {
			break
		}
		v, ty := g.gen(kid)
		// an operand read opaque (the unit's second generation reads a host
		// answer so: a length less a count) is read back as its value at the site
		if !g.ok || (ty.k != want[i] && ty.k != .opq) || ty.errv || ty.merr {
			g.nok()
			break
		}
		xv := g.t(ty)
		g.b.writeln('  ${xv} = ${v};')
		g.pass_fresh(xv, v)
		tv << xv
		tys << ty
	}
	if !g.ok {
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		g.ok = true
		return false, '', nty(.never)
	}
	g.b.writeln('  /* cxn wjoin */')
	g.wjn = native_wjoin_tag + (if sl { x.name } else { '' }) + '|' + ch.name + '|' + j.name
	r, rty := g.gen_eff_vals(tv, tys, n, n.name, g.ds, rt)
	g.wjn = ''
	if !g.ok {
		return false, '', nty(.never)
	}
	return true, r, rty
}

// fstr_fwd: K is a call of a def that forwards its NKIDS arguments to the
// strings builtin TGT (cx-stdlib/strings' verb), unshadowed — the calls
// gen_call_d answers at the builtin's own site
fn (mut g NGen) fstr_fwd(k &CN, tgt string, nkids int) bool {
	if k.k != .call_d || k.c.keys.len != 0 || k.kids.len != nkids || isnil(g.ds)
		|| k.name in g.ds.bindings || (!isnil(g.cap) && k.name in *g.cap) {
		return false
	}
	clp := scope_closure_ptr(g.ds, k.name)
	if isnil(clp) {
		return false
	}
	cl := *clp
	if cl.declared_impure || cl.has_effects || cl.is_idempotent || cl.is_memo
		|| cl.captured_len() != 0 || cl.params.len != nkids || cl.builtin_name != ''
		|| cl.partial_target().len > 0 || cl.operator_head() != '' {
		return false
	}
	t := native_forward_target(&cl) or { return false }
	return t == tgt && !n_shadowed(cl.defining_scope, tgt)
}

// gen_fstr: N is `[$str:translate [$str:reverse [$str:replace S RF RT]] FROM TO]`
// written in place (CN.fstr 2, cn_fresh_str_shape), FROM and TO literals, the
// three names the strings module's verbs: S, RF, RT, FROM and TO read as native
// strings, then ONE 'bfn' host site (native_fstr_name) whose answer is the
// string. Answers false, the generated text taken back, for any other shape;
// the caller then generates the three calls as before.
fn (mut g NGen) gen_fstr(n &CN) (bool, string, &NTy) {
	if n.fstr != 2 || n.kids.len != 3 || n.kids[1].k != .lit || n.kids[2].k != .lit {
		return false, '', nty(.never)
	}
	un := n.kids[0]
	if un.kids.len != 1 || !g.fstr_fwd(un, 'str-reverse', 1) {
		return false, '', nty(.never)
	}
	rn := un.kids[0]
	if !g.fstr_fwd(rn, 'str-replace', 3) {
		return false, '', nty(.never)
	}
	sp := g.snap()
	nf, nc := g.neff, g.ncatch
	g.host_name(un.name)
	g.host_name(rn.name)
	mut tv := []string{}
	mut tys := []&NTy{}
	for kid in [rn.kids[0], rn.kids[1], rn.kids[2], n.kids[1], n.kids[2]] {
		if !g.ok {
			break
		}
		v, t := g.gen(kid)
		if !g.ok || t.k != .str || t.errv {
			g.nok()
			break
		}
		x := g.t(t)
		g.b.writeln('  ${x} = ${v};')
		g.pass_fresh(x, v)
		tv << x
		tys << t
	}
	if !g.ok {
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		g.ok = true
		return false, '', nty(.never)
	}
	g.b.writeln('  /* cxn fstr */')
	r, rt := g.gen_host_vals(tv, tys, NHost{
		kind: 'bfn'
		name: native_fstr_name
		tys:  tys
		rt:   nty(.str)
	})
	if !g.ok {
		return false, '', nty(.never)
	}
	return true, r, rt
}

// gen_concat_jfat: [$concat A… J L…] where J (n.kids[j]) is a join over
// find-all-text written in place (CN.jfat, cn_join_fat_shape) and every
// argument after it a literal (concat_jfat_at): the texts before J are the
// native concat's, RX, S and SEP read in their native shapes, the literals
// after J one literal, and the whole concat ONE 'jfat' host site whose answer
// is the string (cx-private#2052: reverse-complement's `reversed` ran the
// join natively over a find-all-text host that made every one of 2,080,000
// lines a member, then copied them twice — the walker's fused join writes
// each match as it is found into the concat's own buffer). Answers false,
// the generated text taken back, when a shape is not the one expected; the
// caller then generates the concat as before.
fn (mut g NGen) gen_concat_jfat(n &CN, j int) (bool, string, &NTy) {
	jn := n.kids[j]
	if jn.kids.len != 2 || jn.kids[0].kids.len != 2 || isnil(g.ds) {
		return false, '', nty(.never)
	}
	ic := jn.kids[0]
	sp := g.snap()
	mut pre := ''
	mut pret := nty(.str)
	if j > 0 {
		pre, pret = g.gen_builtin('concat', n.kids[..j])
	} else {
		pre, pret = g.str_lit('')
	}
	if !g.ok {
		return false, '', nty(.never)
	}
	rx, rxt := g.gen(ic.kids[0])
	if !g.ok {
		return false, '', nty(.never)
	}
	sv, st := g.gen(ic.kids[1])
	if !g.ok {
		return false, '', nty(.never)
	}
	sep, sept := g.gen(jn.kids[1])
	if !g.ok {
		return false, '', nty(.never)
	}
	mut suf := ''
	mut suft := nty(.str)
	if j + 1 < n.kids.len {
		suf, suft = g.gen_builtin('concat', n.kids[j + 1..])
	} else {
		suf, suft = g.str_lit('')
	}
	if !g.ok {
		return false, '', nty(.never)
	}
	if pret.k != .str || rxt.k != .opq || rxt.errv || st.k != .str || sept.k != .str
		|| suft.k != .str {
		g.undo(sp)
		return false, '', nty(.never)
	}
	mut tv := []string{}
	tys := [nty(.str), rxt, nty(.str), nty(.str), nty(.str)]
	for i, v in [pre, rx, sv, sep, suf] {
		t := g.t(tys[i])
		g.b.writeln('  ${t} = ${v};')
		tv << t
	}
	g.b.writeln('  /* cxn jfat */')
	r, rt := g.gen_host_vals(tv, tys, NHost{
		kind:  'jfat'
		name:  jn.name
		jname: ic.name
		ds:    g.ds
		tys:   tys
		rt:    nty(.str)
	})
	if !g.ok {
		return false, '', nty(.never)
	}
	return true, r, rt
}

fn (mut g NGen) gen_call_b(n &CN) (string, &NTy) {
	if !isnil(g.ds) && (n.name in g.ds.closures || n.name in g.ds.bindings) {
		return g.fail()
	}
	g.host_name(n.name)
	if !g.ok {
		return g.fail()
	}
	if n.name == 'concat' {
		j := concat_jfat_at(n)
		if j >= 0 {
			ok, r, t := g.gen_concat_jfat(n, j)
			if ok {
				return r, t
			}
			if !g.ok {
				return g.fail()
			}
		}
	}
	if n.name == 'kind-of' && n.kids.len == 1 {
		// [$kind-of V] of a value of a native shape (cx-private#2047: the cx
		// pivots queries' cb-cell over a record's int, float and text cells):
		// its kind is known here — the keyword kind_of_name answers for an
		// int, a float, a bool or a string scalar (a native value is never an
		// err) — a 'const' host site of that keyword, its text in NTy.atom
		// (= / != against a keyword literal then a constant). Catching
		// nothing, it counts no catching form
		sp := g.snap()
		_, t := g.gen(n.kids[0])
		if g.ok && !t.errv && t.k in [.i64_, .f64_, .bool_, .str] {
			kn := match t.k {
				.i64_ { 'int' }
				.f64_ { 'float' }
				.bool_ { 'bool' }
				else { 'string' }
			}
			kv, _ := g.gen_host_vals([]string{}, []&NTy{}, NHost{
				kind:  'const'
				knode: cx.mk_scalar(.atom_type, cx.sv_string(kn))
				rt:    nty(.opq)
			})
			if !g.ok {
				return g.fail()
			}
			return kv, &NTy{
				k:    .opq
				atom: kn
			}
		}
		// an opaque value that is no err (neither NTy.errv nor NTy.merr: a
		// cell of an .fcomp answer's row, read through the 'oseq' site — the
		// cx pivots queries' cb-cell over each value): its kind is the
		// evaluator's own answer at a host site, and no err reaches it, so
		// it catches nothing (cx-private#2047)
		opq_ok := g.ok && t.k == .opq && !t.errv && !t.merr
		g.undo(sp)
		if opq_ok {
			return g.gen_builtin(n.name, n.kids)
		}
	}
	if n.name in ['is-err', 'kind-of', 'is-kind'] {
		// an err test catches (cx-private#2047: refused beside an effect call)
		g.ncatch++
	}
	return g.gen_builtin(n.name, n.kids)
}

// native_forward_target answers NAME when a def's body is exactly
// `[$NAME $p1 … $pn]` over its own positional parameters in order (the
// forwarder shape forward_native_fast answers directly): off --strict its
// `::T` / [returns T] annotations are not checked, so the call is NAME's.
fn native_forward_target(cl &Closure) ?string {
	if cl.body().len != 1 || cl.params.len == 0 || cl.params.len != cl.param_specs.len {
		return none
	}
	for sp in cl.param_specs {
		if sp.is_named || sp.is_rest || sp.default_src != '' {
			return none
		}
	}
	b := cl.body()[0]
	if b !is cx.ProgramCall {
		return none
	}
	c := b as cx.ProgramCall
	if !c.explicit_call() || c.path().len > 0 || c.args().len != cl.params.len || c.fallible()
		|| c.must_succeed() || c.arg_labels().any(it != '') {
		return none
	}
	for i, a in c.args() {
		if a !is cx.ProgramBinding {
			return none
		}
		ab := a as cx.ProgramBinding
		if ab.path().len > 0 || ab.type_test() != '' || ab.is_rest() || ab.name != cl.params[i] {
			return none
		}
	}
	return c.name
}

// gen_args generates a call's arguments in order: their C expressions and
// shapes, or g.ok false (an argument the subset refuses, a never, or an err
// argument: native_no_errv).
fn (mut g NGen) gen_args(name string, kids []&CN) ([]string, []&NTy) {
	mut vs := []string{}
	mut ts := []&NTy{}
	// the held value's own call (NGen.hnode): an argument that may be an err
	// is passed on as it is, its host site answering the err (NHost.perr,
	// gen_host_vals; cx-core-code#304)
	own := g.hold > 0 && !isnil(g.hnode) && g.cur == g.hnode
	for kid in kids {
		v0, t0 := g.gen(kid)
		if !g.ok || t0.k == .never {
			g.fail()
			return vs, ts
		}
		v, t := if own { v0, t0 } else { g.narrow(v0, t0) }
		if !g.ok {
			return vs, ts
		}
		vs << v
		ts << t
	}
	if !(if own { native_no_errv_held(ts) } else { native_no_errv(ts) }) {
		g.why = 'call_b ${name}: an err argument'
		g.fail()
	}
	return vs, ts
}

// cn_member_only: every read of SLOT in N is a member path of it, and N
// holds no form that binds names of its own (a comprehension, a fold, a
// loop, a match, a function): the record the slot holds is read, never
// handed on (cx-private#1934 yields in place)
fn cn_member_only(n &CN, slot int) bool {
	if isnil(n) {
		return true
	}
	match n.k {
		.local {
			return n.slot != slot
		}
		.path {
			if n.kids.len == 1 && n.kids[0].k == .local && n.kids[0].slot == slot {
				return n.steps.len >= 1 && n.steps.all(it.kind == .member && it.name_kind == '')
			}
		}
		.lit, .free, .map_, .op, .if_, .logic, .let_, .call_b, .call_d, .cast {}
		else {
			return false
		}
	}
	if !isnil(n.fr) {
		return false
	}
	for kid in n.kids {
		if !cn_member_only(kid, slot) {
			return false
		}
	}
	return true
}

// cn_rip_plain: N is arithmetic over literals, names and their members — it
// calls nothing and builds nothing, so reading it writes no record
fn cn_rip_plain(n &CN) bool {
	if isnil(n) {
		return true
	}
	if !isnil(n.fr) || !isnil(n.c.fbody) {
		return false
	}
	match n.k {
		.lit, .local, .free, .op {}
		.path {
			if !n.steps.all(it.kind == .member && it.name_kind == '') {
				return false
			}
		}
		else {
			return false
		}
	}
	for kid in n.kids {
		if !cn_rip_plain(kid) {
			return false
		}
	}
	return true
}

// cn_rip_member_of: the slot of the name L when N is exactly `$L.KEY`, else -1
fn cn_rip_member_of(n &CN, key string) int {
	if !isnil(n) && n.k == .path && n.kids.len == 1 && n.kids[0].k == .local && n.steps.len == 1
		&& n.steps[0].kind == .member && n.steps[0].name_kind == '' && n.steps[0].name == key {
		return n.kids[0].slot
	}
	return -1
}

// gen_rip_yield is a comprehension's yield written into the item's record
// ITEM (cx-private#1934 yields in place): every member of the literal LIT
// into a temp, then into the record; a literal of another shape builds its
// record as before. ITY is the item's shape. The answer is the record.
// A member the literal copies from the item's own member of the same name
// (`vx: $b.vx`, ISLOT the item's slot) is already there: when every member
// is plain arithmetic (cn_rip_plain: nothing is written between the reads
// and the writes), it is not written again
// (https://github.com/cx-home/cx-private/issues/2052: n-body's advance wrote
// four of a body's seven members back unchanged, twenty stores a step the
// next step's reads then waited on).
fn (mut g NGen) gen_rip_yield(lit &CN, item string, ity &NTy, islot int) (string, &NTy) {
	mut fts := []&NTy{}
	mut vals := []string{}
	for i, kid in lit.kids {
		if lit.c.kinds[i] != 'string' {
			return g.fail()
		}
		v, t := g.gen(kid)
		if !g.ok || t.k == .never || !native_no_errv([t]) {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		fts << t
		vals << enc(tv, t)
	}
	rt := &NTy{
		k:    .rec
		keys: lit.c.keys.clone()
		fts:  fts
	}
	p := g.t(rt)
	mut kept := []int{}
	g.rip_inplace = ity.k == .rec && ity.key() == rt.key()
	if ity.k == .rec && ity.key() == rt.key() {
		g.b.writeln('  ${p} = (uint64_t*)(${item});')
		if native_rip_same_on && islot >= 0 && lit.kids.all(cn_rip_plain(it)) {
			for k, kid in lit.kids {
				if cn_rip_member_of(kid, lit.c.keys[k]) == islot {
					kept << k
				}
			}
		}
	} else {
		g.b.writeln('  ${p} = (uint64_t*)cxn_alloc(ctx, ${8 * vals.len}); if (!${p}) return 1;')
	}
	if kept.len > 0 {
		g.b.writeln('  /* cxn rip-yield kept ${kept.len} */')
	}
	for k, v in vals {
		if k in kept {
			continue
		}
		g.b.writeln('  ${p}[${k}] = ${v};')
	}
	return p, rt
}

// gen_rip_put is a put of an owned fold's step over its accumulator whose
// value is a record literal (NRip; cx-private#1934 records in place): the
// array and the index, then every member of the literal into a temp, as a
// record literal reads them before it is built; then the record at the
// index is written member by member — the fold copied every record of its
// init, so no one else holds it — unless it is a record one of the put's
// checks still reads (a name of an earlier get whose member the literal
// does not copy from it), when a new record is built and put there as
// before. The answer is the accumulator. n-body's pull: two bodies a pair,
// ten pairs a step, no record allocated.
fn (mut g NGen) gen_rip_put(n &CN) (string, &NTy) {
	av, at := g.gen(n.kids[0])
	if !g.ok || at.k == .never {
		return g.fail()
	}
	iv, it := g.gen(n.kids[1])
	if !g.ok || it.k == .never {
		return g.fail()
	}
	lit := n.kids[2]
	mut fts := []&NTy{}
	mut vals := []string{}
	for i, kid in lit.kids {
		if lit.c.kinds[i] != 'string' {
			return g.fail()
		}
		v, t := g.gen(kid)
		if !g.ok || t.k == .never || !native_no_errv([t]) {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		fts << t
		vals << enc(tv, t)
	}
	rt := &NTy{
		k:    .rec
		keys: lit.c.keys.clone()
		fts:  fts
	}
	if !(at.k == .arr && at.array && it.k == .i64_ && rt.key() == at.elem.key()) {
		g.why = 'call_b arr-put: the shapes'
		return g.fail()
	}
	a := g.t(at)
	i := g.t(nty(.i64_))
	g.b.writeln('  ${a} = ${av}; ${i} = ${iv};')
	g.b.writeln('  if (${i} < 1 || ${i} > ${a}->n) return 1;')
	mut cond := []string{}
	rp := g.rip_puts[voidptr(n)] or { NRipPut{} }
	for c in rp.checks {
		if cv := g.rip_var[c] {
			cond << '${cv} != rp_'
		} else {
			// a checked name not generated before the put (another arm's):
			// the put builds its record
			cond = ['0']
			break
		}
	}
	cs := if cond.len > 0 { cond.join(' && ') } else { '1' }
	// the members the literal copies from one name's members of the same
	// name (`x: $a.x` — the body the put replaces, nearly always): when the
	// record at the index IS that name's record, they are already there and
	// only the others are written (gen_rip_yield's note; ten pairs a step,
	// four of seven members each side)
	mut same := []int{}
	mut same_v := ''
	if native_rip_same_on && lit.kids.all(cn_rip_plain(it)) {
		mut by := map[int][]int{}
		for k, kid in lit.kids {
			l := cn_rip_member_of(kid, lit.c.keys[k])
			// (a name kept in C variables, gen_fold_srec, has no record)
			if l >= 0 && (l + g.soff) !in g.srecs {
				by[l] << k
			}
		}
		mut best := -1
		for l, ks in by {
			if ks.len > same.len || (ks.len == same.len && l < best) {
				lt := g.sty(l) or { nty(.never) }
				if lt.k == .rec && lt.key() == rt.key() {
					same = ks.clone()
					best = l
				}
			}
		}
		if best >= 0 {
			lt := g.sty(best) or { nty(.never) }
			same_v = g.read_slot(best, lt)
		} else {
			same = []int{}
		}
	}
	g.b.writeln('  { uint64_t* rp_ = (uint64_t*)(uintptr_t)(${a}->d[${i} - 1]);')
	g.b.writeln('  if (${cs}) {')
	if same.len > 0 && same.len < vals.len {
		g.b.writeln('  if (rp_ == (uint64_t*)(${same_v})) { /* cxn rip-put same ${same.len} */')
		for k, v in vals {
			if k !in same {
				g.b.writeln('  rp_[${k}] = ${v};')
			}
		}
		g.b.writeln('  } else {')
		for k, v in vals {
			g.b.writeln('  rp_[${k}] = ${v};')
		}
		g.b.writeln('  }')
	} else {
		for k, v in vals {
			g.b.writeln('  rp_[${k}] = ${v};')
		}
	}
	g.b.writeln('  } else {')
	g.b.writeln('  rp_ = (uint64_t*)cxn_alloc(ctx, ${8 * vals.len}); if (!rp_) return 1;')
	for k, v in vals {
		g.b.writeln('  rp_[${k}] = ${v};')
	}
	g.b.writeln('  ${a}->d[${i} - 1] = ((uint64_t)(uintptr_t)(rp_)); } }')
	return a, native_built_array(at.elem)
}

// gen_arr_put is [$array:put A I V]: a new array, A's items with V at
// position I (array.md §3; cx-private#1934 NBODY-1: n-body's pair loop puts
// the two pulled bodies into the step's array). I outside 1..size is the
// walker's CXER0100 refusal (array.md §4), so the native run leaves. V's
// shape is the array's item shape, or the call is left to the compiled tree.
// FRESH says A is the answer of a put nested in this call (`[$array:put
// [$array:put A i v] j w]`, n-body's pull): that array is this call's own,
// read by nothing else, so V is written into it in place and no copy is
// made. A small array is copied by a loop, not a memcpy call (n-body's
// five bodies: the call was a sixth of OUT's time in a sample).
fn (mut g NGen) gen_arr_put(vs []string, ts []&NTy, fresh bool) (string, &NTy) {
	if vs.len == 3 && ts[0].k == .arr && ts[0].array && ts[1].k == .i64_
		&& ts[2].key() == ts[0].elem.key() {
		at := native_built_array(ts[0].elem)
		a := g.t(ts[0])
		i := g.t(nty(.i64_))
		v := g.t(ts[0].elem)
		r := g.t(at)
		g.b.writeln('  ${a} = ${vs[0]}; ${i} = ${vs[1]}; ${v} = ${vs[2]};')
		g.b.writeln('  if (${i} < 1 || ${i} > ${a}->n) return 1;')
		if fresh {
			g.b.writeln('  ${r} = ${a};')
		} else {
			g.b.writeln('  ${r} = cxn_arr(ctx, ${a}->n); if (!${r}) return 1;')
			g.b.writeln('  if (${a}->n <= 16) { int64_t k_; for (k_ = 0; k_ < ${a}->n; k_++) ${r}->d[k_] = ${a}->d[k_]; } else memcpy(${r}->d, ${a}->d, 8 * ${a}->n);')
			g.b.writeln('  ${r}->n = ${a}->n;')
		}
		g.b.writeln('  ${r}->d[${i} - 1] = ${enc(v, ts[0].elem)};')
		return r, at
	}
	g.why = 'call_b arr-put: the shapes'
	return g.fail()
}

// join_piece_target: N is a call of a def the array module registers as, or
// forwards to, arr-subarray or arr-reverse (as the call_d arm reads it: a pure
// def with no captures, the target not shadowed) — that target's name, or ''
fn (mut g NGen) join_piece_target(n &CN) string {
	if n.k != .call_d || n.cxf || isnil(g.ds) {
		return ''
	}
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) {
		return ''
	}
	cl := *clp
	if cl.declared_impure || cl.has_effects || cl.is_idempotent || cl.is_memo
		|| cl.captured_len() > 0 || cl.params.len != n.kids.len || cl.partial_target().len > 0
		|| cl.operator_head() != '' {
		return ''
	}
	tgt := if cl.builtin_name != '' {
		cl.builtin_name
	} else {
		native_forward_target(&cl) or { return '' }
	}
	if cl.builtin_name == '' && n_shadowed(cl.defining_scope, tgt) {
		return ''
	}
	if tgt in ['arr-subarray', 'arr-reverse'] {
		return tgt
	}
	return ''
}

// gen_join_slices: [$array:join (P1, P2, …)] whose items are arr-subarray
// calls, arr-reverse calls over an array, or any arrays of one element shape
// (fannkuch-redux's rotate and reversed-prefix, cx-private#2052: a rotation
// was three subarray copies, their sequence, and the join's copy of the
// three — five arena allocations and every item copied twice, for every
// permutation). The pieces are read where they are: each a source pointer
// and a length, the join one allocation, each piece copied once from its
// source (a reversed piece item by item). Answers false, the generated text
// taken back, when an item is not an array of the common shape; the caller
// then generates the join as before.
fn (mut g NGen) gen_join_slices(items []&CN, seq voidptr) (bool, string, &NTy) {
	sp := g.snap()
	mut srcs := []string{}
	mut lens := []string{}
	mut revs := []bool{}
	mut et := nty(.never)
	// a loop name's next value rearranging its own array (loop_inplace,
	// cx-private#2120 S1): the pieces' arrays, starts and lengths as read,
	// each length cut to the array in the join-as-before arm only
	mut iflag := if native_loop_inplace_on && seq in g.inpl_joins { '?' } else { '' }
	mut iavs := []string{}
	mut isvs := []string{}
	mut icuts := []string{}
	mut ipend := []string{}
	// S2 (cx-private#2120, CX_NATIVE_JOIN_OPEN=0: off): the pieces' range
	// tests as one, after every piece is read, and a short piece copied by
	// a word loop (native_join_open_words) in place of a memcpy call
	jopen := native_join_open_on
	mut ichk := []string{}
	for it in items {
		mut tgt := g.join_piece_target(it)
		mut base := it
		mut rev := false
		if tgt == 'arr-reverse' && it.kids.len == 1 {
			rev = true
			base = it.kids[0]
			tgt = g.join_piece_target(base)
		}
		mut pt := nty(.never)
		if tgt == 'arr-subarray' && base.kids.len == 3 {
			a, ta := g.gen(base.kids[0])
			if !g.ok {
				return false, '', nty(.never)
			}
			s, ts := g.gen(base.kids[1])
			if !g.ok {
				return false, '', nty(.never)
			}
			l, tl := g.gen(base.kids[2])
			if !g.ok {
				return false, '', nty(.never)
			}
			if ta.k != .arr || !ta.array || ts.k != .i64_ || tl.k != .i64_ {
				g.undo(sp)
				return false, '', nty(.never)
			}
			av := g.t(ta)
			sv := g.t(nty(.i64_))
			lv := g.t(nty(.i64_))
			if iflag != '' {
				lf := if base.kids[0].k == .local {
					g.loop_inpl[base.kids[0].slot + g.soff] or { '' }
				} else {
					''
				}
				if lf == '' || (iflag != '?' && iflag != lf) {
					iflag = ''
					if !jopen {
						for c in ichk {
							g.b.writeln('  if (${c}) return 1;')
						}
						ichk = []string{}
						for c in ipend {
							g.b.writeln(c)
						}
						ipend = []string{}
					}
				} else {
					iflag = lf
				}
			}
			g.b.writeln('  ${av} = ${a}; ${sv} = ${s}; ${lv} = ${l};')
			chk := '${sv} < 1 || ${sv} > ${av}->n + 1 || ${lv} < 0'
			if jopen || iflag != '' {
				// S2: one test for the lot; a candidate for the in-place arm:
				// its own test validates the pieces, these run in the
				// join-as-before arm only
				ichk << chk
			} else {
				g.b.writeln('  if (${chk}) return 1;')
			}
			cut := '  if (${lv} > ${av}->n - (${sv} - 1)) ${lv} = ${av}->n - (${sv} - 1);'
			icuts << cut
			iavs << av
			isvs << sv
			if iflag == '' && !jopen {
				g.b.writeln(cut)
			} else {
				ipend << cut
			}
			srcs << '(${av}->d + (${sv} - 1))'
			lens << lv
			pt = ta.elem
		} else {
			v, t := g.gen(base)
			if !g.ok {
				return false, '', nty(.never)
			}
			if t.k != .arr || !t.array {
				g.undo(sp)
				return false, '', nty(.never)
			}
			av := g.t(t)
			lv := g.t(nty(.i64_))
			g.b.writeln('  ${av} = ${v}; ${lv} = ${av}->n;')
			iflag = ''
			if !jopen {
				for c in ichk {
					g.b.writeln('  if (${c}) return 1;')
				}
				ichk = []string{}
				for c in ipend {
					g.b.writeln(c)
				}
				ipend = []string{}
			}
			srcs << '${av}->d'
			lens << lv
			pt = t.elem
		}
		if et.k == .never {
			et = pt
		} else if !ty_eq(et, pt) {
			g.undo(sp)
			return false, '', nty(.never)
		}
		revs << rev
	}
	if et.k == .never {
		g.undo(sp)
		return false, '', nty(.never)
	}
	at := native_built_array(et)
	tot := g.t(nty(.i64_))
	r := g.t(at)
	inpl := iflag != '' && iflag != '?' && iavs.len == items.len
	js0 := g.b.len
	if inpl {
		g.gen_join_inplace(iflag, r, iavs, isvs, lens, revs)
		g.inpl_hit = true
		g.b.writeln('  else {')
		lmk := g.lip_mk[iflag] or { '' }
		if lmk != '' {
			// a loop that took no mark at its entry (lz<k>) takes it before
			// the join as before allocates
			lk := lmk[2..]
			g.b.writeln('  if (lz${lk} && !lmk${lk}) { ctx->mark(ctx->arena, ${lmk}); lq${lk} = ((cxn_bump*)ctx->arena)->step; lmk${lk} = 1; }')
		}
	}
	if ichk.len > 0 {
		if jopen {
			g.b.writeln('  if (${ichk.join(' || ')}) return 1; /* cxn join-open */')
		} else {
			for c in ichk {
				g.b.writeln('  if (${c}) return 1;')
			}
		}
	}
	// the cuts after the tests (in the join-as-before arm when an in-place
	// arm stands)
	for c in ipend {
		g.b.writeln(c)
	}
	g.b.writeln('  ${tot} = ${lens.join(' + ')};')
	g.fj = NFj{}
	if native_loop_bound_on && native_loop_inplace_on && jopen && !inpl {
		// S10 part 2: the line padded so a loop that owns this array may
		// rewrite it in place to its stack block (lip_fj_block)
		line := '  ${r} = cxn_arr(ctx, ${tot}); if (!${r}) return 1; /* cxn join-slices */'
		pad := line + ' '.repeat(line.len + 120)
		g.fj = NFj{
			at:   g.b.len
			len:  pad.len
			line: line
			r:    r
			tot:  tot
		}
		g.b.writeln(pad)
	} else {
		g.b.writeln('  ${r} = cxn_arr(ctx, ${tot}); if (!${r}) return 1; /* cxn join-slices */')
	}
	// S10 (cx-private#2120 addendum 7): a fresh join's copy loops test the
	// item bound ('every item < count') as they copy — jb_ the bound's
	// misses, jk_ whether every piece was copied by a loop, jp_ the array
	// they hold — so a loop owning this array as its start (S6's own start)
	// reads the bound with no second pass (CX_NATIVE_LOOP_BOUND=0: off)
	// (an own start exists only under S1: CX_NATIVE_LOOP_INPLACE=0 leaves the join as before)
	jbnd := native_loop_bound_on && native_loop_inplace_on && jopen && !inpl
	if jbnd {
		jd := '  uint64_t jb_ = 0; int jk_ = 0; void* jp_ = 0;'
		if jd !in g.tdecl {
			g.tdecl << jd
		}
		g.b.writeln('  jb_ = 0; jk_ = 1; /* cxn join bound */')
	}
	g.b.writeln('  { int64_t o_ = 0, k_ = 0; (void)k_;')
	for i, src in srcs {
		if revs[i] {
			if jbnd {
				g.b.writeln('    for (k_ = 0; k_ < ${lens[i]}; k_++) { uint64_t x_ = ${src}[${lens[i]} - 1 - k_]; ${r}->d[o_ + k_] = x_; jb_ |= (uint64_t)(x_ >= (uint64_t)${tot}); } o_ += ${lens[i]};')
			} else {
				g.b.writeln('    for (k_ = 0; k_ < ${lens[i]}; k_++) ${r}->d[o_ + k_] = ${src}[${lens[i]} - 1 - k_]; o_ += ${lens[i]};')
			}
		} else {
			if jbnd {
				g.b.writeln('    if (${lens[i]} < ${native_join_open_words}) { for (k_ = 0; k_ < ${lens[i]}; k_++) { uint64_t x_ = ${src}[k_]; ${r}->d[o_ + k_] = x_; jb_ |= (uint64_t)(x_ >= (uint64_t)${tot}); } } else { memcpy(${r}->d + o_, ${src}, 8 * ${lens[i]}); jk_ = 0; } o_ += ${lens[i]};')
			} else if jopen {
				g.b.writeln('    if (${lens[i]} < ${native_join_open_words}) { for (k_ = 0; k_ < ${lens[i]}; k_++) ${r}->d[o_ + k_] = ${src}[k_]; } else memcpy(${r}->d + o_, ${src}, 8 * ${lens[i]}); o_ += ${lens[i]};')
			} else {
				g.b.writeln('    if (${lens[i]}) memcpy(${r}->d + o_, ${src}, 8 * ${lens[i]}); o_ += ${lens[i]};')
			}
		}
	}
	g.b.writeln('    ${r}->n = ${tot}; }')
	if jbnd {
		g.b.writeln('  jp_ = (void*)${r};')
	}
	if inpl {
		g.b.writeln('  } /* cxn loop in-place end */')
		g.lip_skip << js0
		g.lip_skip << g.b.len
	} else {
		g.fresh_join = seq
	}
	return true, r, at
}

// gen_join_inplace writes the in-place arms of a loop name's join
// (loop_inplace, cx-private#2120 S1) as `if (…) {…} [else if (…) {…}]`, R
// the join's answer: FLAG the name's own-array flag, AVS / SVS / LENS the
// pieces' arrays, starts (1-based) and lengths as read (not cut), REVS the
// reversed ones. The caller's `else` arm is the join as before.
//  (a) every piece in its own place — the first starts at 1, each starts
//      where the one before ends, the last runs to the end (its length at
//      least what is left: the one length test): a reversed piece is a
//      two-ended swap, the others no code;
//  (b) a prefix rotated — the second piece starts at 1, the first right
//      after it, the rest each in its own place from there: the prefix's
//      short side (at most 32 items) saved, the long side moved, the short
//      side put back.
fn (mut g NGen) gen_join_inplace(flag string, r string, avs []string, svs []string, lens []string, revs []bool) {
	k := avs.len
	a0 := avs[0]
	mut same := []string{}
	for q in 1 .. k {
		same << '${avs[q]} == ${a0}'
	}
	sm := if same.len > 0 { ' && ' + same.join(' && ') } else { '' }
	// (a): the test validates the pieces itself (the range tests run in the
	// join-as-before arm only): each piece but the last of a length >= 0,
	// the last starting within the array and running to its end
	mut ca := ['${svs[0]} == 1']
	for q in 1 .. k {
		ca << '${lens[q - 1]} >= 0'
		ca << '${svs[q]} == ${svs[q - 1]} + ${lens[q - 1]}'
	}
	ca << '${svs[k - 1]} <= ${a0}->n + 1'
	ca << '${lens[k - 1]} >= ${a0}->n - (${svs[k - 1]} - 1)'
	g.b.writeln('  /* cxn loop in-place */')
	g.b.writeln('  if (${flag}${sm} && ${ca.join(' && ')}) {')
	if revs.any(it) {
		g.b.writeln('    uint64_t* d_ = ${a0}->d; int64_t i_, j_; uint64_t x_;')
		for q in 0 .. k {
			if !revs[q] {
				continue
			}
			ln := if q == k - 1 { '(${a0}->n - (${svs[q]} - 1))' } else { lens[q] }
			g.b.writeln('    for (i_ = ${svs[q]} - 1, j_ = ${svs[q]} - 2 + ${ln}; i_ < j_; i_++, j_--) { x_ = d_[i_]; d_[i_] = d_[j_]; d_[j_] = x_; }')
		}
	}
	g.b.writeln('    ${r} = ${a0};')
	g.b.writeln('  }')
	if k < 2 || revs[0] || revs[1] {
		return
	}
	// (b): source order second, first, third, …
	mut cb := ['${svs[1]} == 1', '${lens[1]} >= 0', '${svs[0]} == 1 + ${lens[1]}']
	l0 := if k == 2 { '(${a0}->n - (${svs[0]} - 1))' } else { lens[0] }
	if k == 2 {
		cb << '${svs[0]} <= ${a0}->n + 1'
		cb << '${lens[0]} >= ${a0}->n - (${svs[0]} - 1)'
	} else {
		cb << '${lens[0]} >= 0'
		cb << '${svs[2]} == ${svs[0]} + ${lens[0]}'
		for q in 3 .. k {
			cb << '${lens[q - 1]} >= 0'
			cb << '${svs[q]} == ${svs[q - 1]} + ${lens[q - 1]}'
		}
		cb << '${svs[k - 1]} <= ${a0}->n + 1'
		cb << '${lens[k - 1]} >= ${a0}->n - (${svs[k - 1]} - 1)'
		if revs[2..].any(it) {
			// a reversed piece past the rotation: (b) does not reverse it
			return
		}
	}
	l1 := lens[1]
	cb << '(${l1} <= 32 || ${l0} <= 32)'
	g.b.writeln('  else if (${flag}${sm} && ${cb.join(' && ')}) {')
	g.b.writeln('    uint64_t* d_ = ${a0}->d; uint64_t t_[32]; int64_t q_, l0_ = ${l0}, l1_ = ${l1};')
	g.b.writeln('    if (l1_ <= 32) {')
	g.b.writeln('      for (q_ = 0; q_ < l1_; q_++) t_[q_] = d_[q_];')
	g.b.writeln('      if (l0_ < 32) { for (q_ = 0; q_ < l0_; q_++) d_[q_] = d_[q_ + l1_]; } else memmove(d_, d_ + l1_, 8 * (size_t)l0_);')
	g.b.writeln('      for (q_ = 0; q_ < l1_; q_++) d_[l0_ + q_] = t_[q_];')
	g.b.writeln('    } else {')
	g.b.writeln('      for (q_ = 0; q_ < l0_; q_++) t_[q_] = d_[l1_ + q_];')
	g.b.writeln('      memmove(d_ + l0_, d_, 8 * (size_t)l1_);')
	g.b.writeln('      for (q_ = 0; q_ < l0_; q_++) d_[q_] = t_[q_];')
	g.b.writeln('    }')
	g.b.writeln('    ${r} = ${a0};')
	g.b.writeln('  }')
}

fn (mut g NGen) gen_builtin(name string, kids []&CN) (string, &NTy) {
	// an item consumer over a comprehension whose yield may keep an err
	// beside the items (cx-core-code#305 piece 2): gen_kept_consumer
	if g.keepw == 0 && name in ['first', 'last', 'nth', 'str-join', 'sum'] && kids.len >= 1
		&& kids[0].k == .for_ && !isnil(kids[0].fr) && g.yield_may_keep(kids[0].fr) {
		held := g.hold > 0 && !isnil(g.hnode) && g.cur == g.hnode
		lit_nth := name == 'nth' && kids.len == 2 && kids[1].k == .lit && kids[1].v.is_scalar_node()
			&& kids[1].v.scalar_kind() == .int_type
		if (name != 'sum' || held) && (name != 'nth' || lit_nth) {
			return g.gen_kept_consumer(name, kids, held)
		}
	}
	// [$array:join (P1, P2, …)] over a literal sequence of slices: one
	// allocation, each piece copied once from its source (gen_join_slices)
	if name == 'arr-join' && kids.len == 1 && kids[0].k == .seq && kids[0].c.kinds.len == 0
		&& kids[0].kids.len >= 2 {
		ok, r, t := g.gen_join_slices(kids[0].kids, voidptr(kids[0]))
		if ok {
			return r, t
		}
		if !g.ok {
			return g.fail()
		}
	}
	// [$max (A, B, …)] / [$min (A, B, …)] over a literal of ints: compares,
	// no array (native_rec_value_on (b), cx-private#2120 S3 — fannkuch-redux's
	// leaf tally built a 2-item array for each of its 12!/2 pairs)
	if native_rec_value_on && name in ['max', 'min'] && kids.len == 1 && kids[0].k == .seq
		&& kids[0].c.kinds.len == 0 && kids[0].kids.len >= 2 {
		sp := g.snap()
		mut ivs := []string{}
		for kid in kids[0].kids {
			v, t := g.gen(kid)
			if !g.ok || t.k != .i64_ {
				ivs = []
				break
			}
			tv := g.t(nty(.i64_))
			g.b.writeln('  ${tv} = ${v};')
			ivs << tv
		}
		if ivs.len == kids[0].kids.len {
			op := if name == 'max' { '>' } else { '<' }
			r := g.t(nty(.i64_))
			g.b.writeln('  ${r} = ${ivs[0]};')
			for iv in ivs[1..] {
				g.b.writeln('  if (${iv} ${op} ${r}) ${r} = ${iv};')
			}
			return r, nty(.i64_)
		}
		sk0, fs0 := g.sink, g.fsink
		g.undo(sp)
		g.sink, g.fsink = sk0, fs0
	}
	// [$sum [?for … [yield E]]]: the yields fold as they come (gen_for's
	// sink) — the collection was built only to be summed (spectral-norm's row:
	// one array of N products a row, the run's arena holding every row's)
	if name == 'sum' && kids.len == 1 && kids[0].k == .for_ && !isnil(kids[0].fr)
		&& voidptr(kids[0].fr) != g.keepc {
		g.sink = voidptr(kids[0].fr)
	}
	if name == 'first' && kids.len == 1 && kids[0].k == .for_ && !isnil(kids[0].fr)
		&& voidptr(kids[0].fr) != g.keepc {
		g.fsink = voidptr(kids[0].fr)
	}
	// [$count [?for … [yield E]]]: the count reads the items' number only, so
	// an err E's own call answers is kept beside the items (gen_for's keepn,
	// cx-core-code#305) — the walker's count over it
	if kids.len >= 1 && kids[0].k == .for_ && !isnil(kids[0].fr)
		&& ((name == 'count' && kids.len == 1) || voidptr(kids[0].fr) == g.keepc) {
		g.keepf = voidptr(kids[0].fr)
	}
	// [\$count [?for … [yield \$x]]]: a yield of a slot's native value (never
	// an err, never the empty sequence) adds one to the count and keeps no
	// item — k-nucleotide's occurrences kept every matching window, a header
	// and an item word each (cx-private#2121: 74.7 MB of arena at 25M)
	if name == 'count' && kids.len == 1 && kids[0].k == .for_ && !isnil(kids[0].fr)
		&& voidptr(kids[0].fr) != g.keepc && native_count_sink_on {
		g.csink = voidptr(kids[0].fr)
	}
	g.keepc = unsafe { nil }
	vs, ts := g.gen_args(name, kids)
	g.csink = unsafe { nil }
	g.sink = unsafe { nil }
	g.fsink = unsafe { nil }
	g.keepf = unsafe { nil }
	if g.sunk {
		g.sunk = false
		if !g.ok {
			return g.fail()
		}
		return vs[0], ts[0]
	}
	if !g.ok {
		return g.fail()
	}
	if ts.any(it.merr) {
		// the held value's own call over a value that may be an err (gen_args
		// passed it on): no native arm, the evaluator's builtin at a host site
		// that answers an err argument as the item (NHost.perr)
		mut tvs := []string{}
		for i, v in vs {
			tv := g.t(ts[i])
			g.b.writeln('  ${tv} = ${v};')
			g.pass_fresh(tv, v)
			tvs << tv
		}
		if builtin_fn_name(name) {
			return g.gen_host_vals(tvs, ts, NHost{
				bname: name
				tys:   ts
				rt:    nty(.opq)
			})
		}
		if builtin_is_impure(name) || name == 'env-stack' {
			return g.fail()
		}
		return g.gen_host_vals(tvs, ts, NHost{
			kind: 'bfn'
			name: name
			tys:  ts
			rt:   nty(.opq)
		})
	}
	match name {
		'map-get' {
			// a record's member by a literal key (cx-private#2051: n-body's
			// offset reads [$map:get $b $k], $k an inlined call's literal):
			// the field read, as a path step reads it; any other key or map
			// stays the compiled tree's
			if vs.len == 2 && ts[0].k == .rec {
				if key := g.lit_key(kids[1]) {
					idx := ts[0].keys.index(key)
					if idx >= 0 {
						ft := ts[0].fts[idx]
						return dec('(${vs[0]})[${idx}]', ft), ft
					}
				}
			}
		}
		'concat' {
			// strings only (an int or float operand is its image: the
			// compiled tree's): one arena block, header then bytes
			if vs.len >= 1 && vs.len <= 8 && ts.all(it.k == .str) {
				mut tv := []string{}
				for v in vs {
					t := g.t(nty(.str))
					g.b.writeln('  ${t} = ${v};')
					tv << t
				}
				ln := g.t(nty(.i64_))
				g.b.writeln('  ${ln} = ${tv.map('${it}->n').join(' + ')};')
				r := g.t(nty(.str))
				g.b.writeln('  ${r} = (cxs*)cxn_alloc(ctx, 16 + ${ln}); if (!${r}) return 1;')
				g.b.writeln('  { uint8_t* d_ = (uint8_t*)(${r} + 1); int64_t o_ = 0;')
				for t in tv {
					g.b.writeln('    if (${t}->n) { memcpy(d_ + o_, ${t}->p, (size_t)${t}->n); o_ += ${t}->n; }')
				}
				g.b.writeln('    ${r}->n = ${ln}; ${r}->p = d_; }')
				g.gen_fresh_drop(vs)
				return r, nty(.str)
			}
		}
		'str-length', 'string-length' {
			// str:length forwards here (cx-private#1959: k-nucleotide's
			// `[$str:length $s]` refused the def), and the builtin
			// string-length of a text answers the same (cx-private#2047: the
			// cx pivots queries' cb-isdate; any other argument is the
			// compiled tree's invoke_builtin below): the string's characters,
			// as the walker's `s.runes().len` counts them — one per UTF-8
			// lead byte (a cx string is valid UTF-8)
			if vs.len == 1 && ts[0].k == .str {
				sv := g.t(nty(.str))
				i := g.t(nty(.i64_))
				r := g.t(nty(.i64_))
				if os.getenv('CX_NATIVE_ASCII_BLOCKS') != '0' {
					// the ASCII bytes at the text's start are a character each
					// (cxn_asc, 64 bytes a step); the lead bytes after them are
					// counted as before. CX_NATIVE_ASCII_BLOCKS=0: every byte
					g.b.writeln('  ${sv} = ${vs[0]}; ${i} = cxn_asc(${sv}->p, ${sv}->n); ${r} = ${i}; /* cxn str-length blocks */')
					g.b.writeln('  for (; ${i} < ${sv}->n; ${i}++) if ((${sv}->p[${i}] & 0xC0) != 0x80) ${r}++;')
					return r, nty(.i64_)
				}
				g.b.writeln('  ${sv} = ${vs[0]}; ${r} = 0;')
				g.b.writeln('  for (${i} = 0; ${i} < ${sv}->n; ${i}++) if ((${sv}->p[${i}] & 0xC0) != 0x80) ${r}++;')
				return r, nty(.i64_)
			}
		}
		'str-slice' {
			// str:slice forwards here (cx-private#2052: fasta's ALU lines, each
			// cut out of the 574-letter doubled repeat — the call left for the
			// evaluator, which made the text a node and built its long-string
			// index again at every call, and the slice came back opaque): the
			// code points A..B of a string, 1-based and inclusive, clamped as
			// str_slice_text clamps them (A below 1 is 1, B past the text is
			// its end, an empty or backward range the empty string). While the
			// first B bytes are ASCII the code points are the bytes; otherwise
			// the lead bytes are counted (a cx string is valid UTF-8). An int
			// outside the walker's int argument (s_arg_int: 32 bits) leaves
			// the call to the compiled tree. CX_NATIVE_SLICE=0: off
			if vs.len == 3 && ts[0].k == .str && ts[1].k == .i64_ && ts[2].k == .i64_
				&& os.getenv('CX_NATIVE_SLICE') != '0' {
				sv := g.t(nty(.str))
				a := g.t(nty(.i64_))
				e := g.t(nty(.i64_))
				r := g.t(nty(.str))
				g.b.writeln('  ${sv} = ${vs[0]}; ${a} = ${vs[1]}; ${e} = ${vs[2]};')
				g.b.writeln('  if (${a} < -2147483647 || ${a} > 2147483647 || ${e} < -2147483647 || ${e} > 2147483647) return 1;')
				g.b.writeln('  { const uint8_t* p_ = ${sv}->p; int64_t n_ = ${sv}->n, bs_ = -1, be_ = n_, m_, k_ = 0, c_ = 0; int asc_ = 1; uint64_t w_;')
				g.b.writeln('    if (${a} < 1) ${a} = 1;')
				g.b.writeln('    if (${e} >= ${a}) {')
				g.b.writeln('      m_ = ${e} < n_ ? ${e} : n_;')
				if os.getenv('CX_NATIVE_ASCII_BLOCKS') != '0' {
					// the first B bytes tested 64 a step (cxn_asc)
					g.b.writeln('      asc_ = cxn_asc(p_, m_) == m_; (void)w_; /* cxn str-slice blocks */')
				} else {
					g.b.writeln('      for (; k_ + 8 <= m_; k_ += 8) { memcpy(&w_, p_ + k_, 8); if (w_ & 0x8080808080808080ULL) { asc_ = 0; break; } }')
					g.b.writeln('      if (asc_) for (; k_ < m_; k_++) if (p_[k_] & 0x80) { asc_ = 0; break; }')
				}
				g.b.writeln('      if (asc_) { if (${a} <= m_) { bs_ = ${a} - 1; be_ = m_; } }')
				g.b.writeln('      else for (k_ = 0; k_ < n_; k_++) if ((p_[k_] & 0xC0) != 0x80) { if (c_ == ${a} - 1) bs_ = k_; if (c_ == ${e}) { be_ = k_; break; } c_++; }')
				g.b.writeln('    }')
				g.b.writeln('    if (bs_ < 0) bs_ = be_ = 0;')
				g.b.writeln('    ${r} = (cxs*)cxn_alloc(ctx, 16 + (be_ - bs_)); if (!${r}) return 1;')
				g.b.writeln('    { uint8_t* d_ = (uint8_t*)(${r} + 1); if (be_ > bs_) memcpy(d_, p_ + bs_, (size_t)(be_ - bs_)); ${r}->n = be_ - bs_; ${r}->p = d_; } } /* cxn str-slice */')
				return r, nty(.str)
			}
		}
		'sqrt' {
			if vs.len == 1 && (ts[0].k == .i64_ || ts[0].k == .f64_) {
				r := g.t(nty(.f64_))
				g.b.writeln('  ${r} = cxn_sqrt(${widen(vs[0], ts[0])});')
				return r, nty(.f64_)
			}
		}
		'pow' {
			// two ints: the walker's exact power (math_exact_int_pow), an int
			// while it fits int64 (cx-private#1997: mandelbrot's byte packing);
			// a negative exponent (a float on the walker) or an overflow (a
			// bigint) leaves the call to the compiled tree
			if vs.len == 2 && ts[0].k == .i64_ && ts[1].k == .i64_ {
				r := g.t(nty(.i64_))
				// a literal base 2^m (cx-private#2119 C1: mandelbrot's
				// [$pow 2 [- 7 $k]], once per set pixel — the loop below was
				// 0.8 % of the row's cycles): 2^(m e) is a shift while m e
				// <= 62; a negative exponent or a larger one leaves the run,
				// as the loop's overflow does (CX_NATIVE_POW_SHIFT=0: the loop)
				m := native_pow_shift_log2(vs[0])
				if m > 0 && native_pow_shift_on {
					g.b.writeln('  { int64_t e_ = ${vs[1]}; if (e_ < 0 || e_ > ${62 / m}) return 1; ${r} = (int64_t)((uint64_t)1 << (${m} * e_)); } /* cxn pow shift */')
					return r, nty(.i64_)
				}
				g.b.writeln('  { int64_t b_ = ${vs[0]}, e_ = ${vs[1]}, p_ = 1; if (e_ < 0) return 1;')
				g.b.writeln('    while (e_ > 0) { if ((e_ & 1) && cxn_mul_ovf(p_, b_, &p_)) return 1; e_ >>= 1; if (e_ > 0 && cxn_mul_ovf(b_, b_, &b_)) return 1; }')
				g.b.writeln('    ${r} = p_; }')
				return r, nty(.i64_)
			}
			// a float operand answers the float power on the walker
			if vs.len == 2 && (ts[0].k == .i64_ || ts[0].k == .f64_)
				&& (ts[1].k == .i64_ || ts[1].k == .f64_)
				&& !(ts[0].k == .i64_ && ts[1].k == .i64_) {
				r := g.t(nty(.f64_))
				g.b.writeln('  ${r} = ctx->pow_(${widen(vs[0], ts[0])}, ${widen(vs[1], ts[1])});')
				return r, nty(.f64_)
			}
		}
		'math-floor-div', 'math-floor-mod' {
			// two ints (cx-private#2047: the cx pivots queries' cb-days, whose
			// [$cbmath:floor-div …] answered opaque at a 'bfn' host site, so
			// where no training run noted its shape its n-ary + refused):
			// math_floor_divmod's int lane — the truncated pair, the quotient
			// one step down and the remainder one divisor up when the
			// remainder's sign disagrees with the divisor's. A zero divisor
			// (an err) and MIN by -1 (floor-div's bigint answer) leave the
			// run; the walker answers them
			if vs.len == 2 && ts[0].k == .i64_ && ts[1].k == .i64_ {
				a := g.t(nty(.i64_))
				b := g.t(nty(.i64_))
				q := g.t(nty(.i64_))
				r := g.t(nty(.i64_))
				g.b.writeln('  ${a} = ${vs[0]}; ${b} = ${vs[1]};')
				g.b.writeln('  if (${b} == 0 || (${a} == (-9223372036854775807LL - 1) && ${b} == -1)) return 1;')
				g.b.writeln('  ${q} = ${a} / ${b}; ${r} = ${a} % ${b};')
				g.b.writeln('  if (${r} != 0 && ((${r} < 0) != (${b} < 0))) { ${q} -= 1; ${r} += ${b}; }')
				res := if name == 'math-floor-div' { q } else { r }
				return res, nty(.i64_)
			}
		}
		'idiv', 'mod' {
			if vs.len == 2 && ts[0].k == .i64_ && ts[1].k == .i64_ {
				op := if name == 'idiv' { '/' } else { '%' }
				r := g.t(nty(.i64_))
				g.b.writeln('  if (${vs[1]} == 0 || (${vs[0]} == (-9223372036854775807LL - 1) && ${vs[1]} == -1)) return 1;')
				// a divisor read from a free int name whose scope held K > 1
				// when the unit was generated (fasta's `[% … $im]`, $im a
				// module const: one 64-bit division for each of 200,000,000
				// letters, on the seed's own dependency chain): the division
				// by the literal K behind a test of the variable — the C
				// compiler's multiply and shift — and the plain division for
				// any other value the call reads
				kn := g.fnote[vs[1]] or { i64(0) }
				if kn > 1 && os.getenv('CX_NATIVE_KDIV') != '0' {
					// two statements, the other value's divisor read through a
					// volatile: as one expression, `(v == K) ? a % K : a % v`,
					// the C compiler joins the arms into the division by the
					// variable again (box-2, 300,000,000 steps of the stream:
					// 1.36 s that way, 1.35 s plain, 1.17 s kept apart)
					g.b.writeln('  if (${vs[1]} == ${kn}LL) ${r} = (${vs[0]}) ${op} ${kn}LL; else { volatile int64_t kv_ = ${vs[1]}; ${r} = (${vs[0]}) ${op} kv_; } /* cxn kdiv */')
				} else {
					g.b.writeln('  ${r} = (${vs[0]}) ${op} (${vs[1]});')
				}
				return r, nty(.i64_)
			}
		}
		'not' {
			if vs.len == 1 && ts[0].k == .bool_ {
				r := g.t(nty(.bool_))
				g.b.writeln('  ${r} = !(${vs[0]});')
				return r, nty(.bool_)
			}
		}
		'count' {
			if vs.len == 1 && ts[0].k == .arr {
				return '((int64_t)(${vs[0]})->n)', nty(.i64_)
			}
		}
		'first' {
			if vs.len == 1 && ts[0].k == .arr {
				et := ts[0].elem
				r := g.t(et)
				g.b.writeln('  if ((${vs[0]})->n == 0) return 1;')
				g.b.writeln('  ${r} = ${dec('(${vs[0]})->d[0]', et)};')
				return r, et
			}
		}
		'last' {
			// cx-private#1836 (fasta): an empty collection leaves for the compiled tree
			if vs.len == 1 && ts[0].k == .arr {
				et := ts[0].elem
				a := g.t(ts[0])
				r := g.t(et)
				g.b.writeln('  ${a} = ${vs[0]}; if (${a}->n == 0) return 1;')
				g.b.writeln('  ${r} = ${dec('${a}->d[${a}->n - 1]', et)};')
				return r, et
			}
		}
		'nth' {
			// a tuple's item by a literal 1-based position (cx-private#1934
			// s2b: fasta's `[$nth $row 2]` over a T(s;f;) row, the fold's
			// cumulative probability): the item's own shape, read in place;
			// a position outside the tuple or not a literal leaves the def
			if vs.len == 2 && ts[0].k == .tup && ts[1].k == .i64_ && kids[1].k == .lit
				&& kids[1].v.is_scalar_node() && kids[1].v.scalar_kind() == .int_type {
				idx := scalar_int(kids[1].v) or { return g.fail() }
				if idx < 1 || idx > ts[0].fts.len {
					return g.fail()
				}
				ft := ts[0].fts[int(idx - 1)]
				p := g.t(ts[0])
				r := g.t(ft)
				g.b.writeln('  ${p} = ${vs[0]};')
				g.b.writeln('  ${r} = ${dec('${p}[${idx - 1}]', ft)};')
				return r, ft
			}
			// a collection's item by its 1-based position, of any element shape
			// (fasta's draw read a letter from a sequence of strings and was
			// refused at call_b nth); a position outside 1..n leaves for the
			// compiled tree, which answers the walker's way
			if vs.len == 2 && ts[0].k == .arr && ts[1].k == .i64_ {
				et := ts[0].elem
				a := g.t(ts[0])
				i := g.t(nty(.i64_))
				r := g.t(et)
				g.b.writeln('  ${a} = ${vs[0]}; ${i} = ${vs[1]};')
				g.b.writeln('  if (${i} < 1 || ${i} > ${a}->n) return 1;')
				g.b.writeln('  ${r} = ${dec('${a}->d[${i} - 1]', et)};')
				return r, et
			}
		}
		'max', 'min' {
			// ints only: one non-empty collection, or several int arguments
			op := if name == 'max' { '>' } else { '<' }
			if vs.len == 1 && ts[0].k == .arr && ts[0].elem.k == .i64_ {
				a := g.t(ts[0])
				r := g.t(nty(.i64_))
				i := g.t(nty(.i64_))
				g.b.writeln('  ${a} = ${vs[0]}; if (${a}->n == 0) return 1; ${r} = (int64_t)${a}->d[0];')
				g.b.writeln('  for (${i} = 1; ${i} < ${a}->n; ${i}++) { if ((int64_t)${a}->d[${i}] ${op} ${r}) ${r} = (int64_t)${a}->d[${i}]; }')
				return r, nty(.i64_)
			}
			if vs.len > 1 && ts.all(it.k == .i64_) {
				r := g.t(nty(.i64_))
				g.b.writeln('  ${r} = ${vs[0]};')
				for i in 1 .. vs.len {
					g.b.writeln('  if ((${vs[i]}) ${op} ${r}) ${r} = ${vs[i]};')
				}
				return r, nty(.i64_)
			}
		}
		'arr-size' {
			if vs.len == 1 && ts[0].k == .arr && ts[0].array {
				return '((int64_t)(${vs[0]})->n)', nty(.i64_)
			}
		}
		'arr-get' {
			if vs.len == 2 && ts[0].k == .arr && ts[0].array && ts[1].k == .i64_ {
				et := ts[0].elem
				a := g.t(ts[0])
				i := g.t(nty(.i64_))
				r := g.t(et)
				g.b.writeln('  ${a} = ${vs[0]}; ${i} = ${vs[1]};')
				g.b.writeln('  if (${i} < 1 || ${i} > ${a}->n) return 1;')
				g.b.writeln('  ${r} = ${dec('${a}->d[${i} - 1]', et)};')
				return r, et
			}
		}
		'arr-put' {
			return g.gen_arr_put(vs, ts, false)
		}
		'range' {
			// [$range LO HI] / [$range LO HI STEP] over ints as a value: the
			// walker's inclusive int sequence (invoke_builtin's 'range' arm) —
			// empty when the direction disagrees with the step; a zero step,
			// or a count past the arena's reach, leaves for the walker
			// (CXER0100 is its own). fasta's line-starts, binary-trees' depths
			// (cx-private#2046, item F).
			if vs.len in [2, 3] && ts.all(it.k == .i64_) {
				rst := &NTy{
					k:     .arr
					elem:  nty(.i64_)
					array: false
					mark:  seq_marker_name
				}
				rlv := g.t(nty(.i64_))
				rhv := g.t(nty(.i64_))
				rsv := g.t(nty(.i64_))
				rcnt := g.t(nty(.i64_))
				rk := g.t(nty(.i64_))
				rr := g.t(rst)
				rstep := if vs.len == 3 { vs[2] } else { '1' }
				g.b.writeln('  ${rlv} = ${vs[0]}; ${rhv} = ${vs[1]}; ${rsv} = ${rstep};')
				g.b.writeln('  if (${rsv} == 0) return 1;')
				g.b.writeln('  if (${rsv} > 0) ${rcnt} = ${rhv} < ${rlv} ? 0 : (int64_t)(((uint64_t)${rhv} - (uint64_t)${rlv}) / (uint64_t)${rsv} + 1);')
				g.b.writeln('  else ${rcnt} = ${rhv} > ${rlv} ? 0 : (int64_t)(((uint64_t)${rlv} - (uint64_t)${rhv}) / ((uint64_t)0 - (uint64_t)${rsv}) + 1);')
				g.b.writeln('  if (${rcnt} < 0 || ${rcnt} > (1LL << 28)) return 1;')
				g.b.writeln('  ${rr} = cxn_arr(ctx, ${rcnt}); if (!${rr}) return 1;')
				g.b.writeln('  for (${rk} = 0; ${rk} < ${rcnt}; ${rk}++) ${rr}->d[${rk}] = (uint64_t)${rlv} + (uint64_t)${rk} * (uint64_t)${rsv};')
				g.b.writeln('  ${rr}->n = ${rcnt};')
				return rr, rst
			}
		}
		'arr-reverse' {
			if vs.len == 1 && ts[0].k == .arr && ts[0].array {
				at := native_built_array(ts[0].elem)
				a := g.t(ts[0])
				r := g.t(at)
				i := g.t(nty(.i64_))
				g.b.writeln('  ${a} = ${vs[0]}; ${r} = cxn_arr(ctx, ${a}->n); if (!${r}) return 1;')
				g.b.writeln('  for (${i} = 0; ${i} < ${a}->n; ${i}++) ${r}->d[${i}] = ${a}->d[${a}->n - 1 - ${i}];')
				g.b.writeln('  ${r}->n = ${a}->n;')
				return r, at
			}
		}
		'arr-subarray' {
			if vs.len == 3 && ts[0].k == .arr && ts[0].array && ts[1].k == .i64_ && ts[2].k == .i64_ {
				at := native_built_array(ts[0].elem)
				a := g.t(ts[0])
				st := g.t(nty(.i64_))
				ln := g.t(nty(.i64_))
				r := g.t(at)
				g.b.writeln('  ${a} = ${vs[0]}; ${st} = ${vs[1]}; ${ln} = ${vs[2]};')
				g.b.writeln('  if (${st} < 1 || ${st} > ${a}->n + 1 || ${ln} < 0) return 1;')
				g.b.writeln('  if (${ln} > ${a}->n - (${st} - 1)) ${ln} = ${a}->n - (${st} - 1);')
				g.b.writeln('  ${r} = cxn_arr(ctx, ${ln}); if (!${r}) return 1;')
				g.b.writeln('  if (${ln} > 0) memcpy(${r}->d, ${a}->d + (${st} - 1), 8 * ${ln});')
				g.b.writeln('  ${r}->n = ${ln};')
				return r, at
			}
		}
		'arr-windows' {
			// [$array:windows A K] over an array of any element shape
			// (cx-private#1961, DIVERGE-1: k-nucleotide's k-mers over A[s] were
			// refused): the windows of K items in order, each an array that is
			// a view of A's items (arr_native_windows answers slices too, so
			// no window copies its items); K above the size answers no window;
			// K below 1 leaves for the compiled tree, whose walker refuses it
			if vs.len == 2 && ts[0].k == .arr && ts[0].array && ts[1].k == .i64_ {
				wt := native_built_array(ts[0].elem)
				at := native_built_array(wt)
				a := g.t(ts[0])
				k := g.t(nty(.i64_))
				nw := g.t(nty(.i64_))
				i := g.t(nty(.i64_))
				r := g.t(at)
				g.b.writeln('  ${a} = ${vs[0]}; ${k} = ${vs[1]};')
				g.b.writeln('  if (${k} < 1) return 1;')
				g.b.writeln('  ${nw} = ${k} > ${a}->n ? 0 : ${a}->n - ${k} + 1;')
				g.b.writeln('  ${r} = cxn_arr(ctx, ${nw}); if (!${r}) return 1;')
				g.b.writeln('  if (${nw} > 0) { cxa* w_ = (cxa*)cxn_alloc(ctx, (int64_t)sizeof(cxa) * ${nw}); if (!w_) return 1;')
				g.b.writeln('    for (${i} = 0; ${i} < ${nw}; ${i}++) { w_[${i}].n = ${k}; w_[${i}].d = ${a}->d + ${i}; ${r}->d[${i}] = (uint64_t)(uintptr_t)&w_[${i}]; } }')
				g.b.writeln('  ${r}->n = ${nw};')
				return r, at
			}
		}
		'arr-join' {
			// a sequence or an array whose every item is an array: the
			// items concatenated
			if vs.len == 1 && ts[0].k == .arr && ts[0].elem.k == .arr && ts[0].elem.array {
				at := native_built_array(ts[0].elem.elem)
				a := g.t(ts[0])
				tot := g.t(nty(.i64_))
				i := g.t(nty(.i64_))
				r := g.t(at)
				g.b.writeln('  ${a} = ${vs[0]}; ${tot} = 0;')
				g.b.writeln('  if (${a}->n == 0) return 1;')
				g.b.writeln('  for (${i} = 0; ${i} < ${a}->n; ${i}++) ${tot} += ((cxa*)(uintptr_t)${a}->d[${i}])->n;')
				g.b.writeln('  ${r} = cxn_arr(ctx, ${tot}); if (!${r}) return 1; ${r}->n = 0;')
				g.b.writeln('  for (${i} = 0; ${i} < ${a}->n; ${i}++) { cxa* p_ = (cxa*)(uintptr_t)${a}->d[${i}]; if (p_->n) memcpy(${r}->d + ${r}->n, p_->d, 8 * p_->n); ${r}->n += p_->n; }')
				return r, at
			}
		}
		'str-join' {
			// a sequence or array of strings joined by a string separator
			// (cx-private#1934 s2b: `str:join` forwards here; the walker
			// writes every string member as written, an empty collection
			// joins to the empty string): one arena block, header then bytes
			if vs.len == 2 && ts[0].k == .arr && ts[0].elem.k == .str && ts[1].k == .str {
				a := g.t(ts[0])
				sp := g.t(nty(.str))
				ln := g.t(nty(.i64_))
				i := g.t(nty(.i64_))
				r := g.t(nty(.str))
				g.b.writeln('  ${a} = ${vs[0]}; ${sp} = ${vs[1]}; ${ln} = 0;')
				g.b.writeln('  for (${i} = 0; ${i} < ${a}->n; ${i}++) ${ln} += ((cxs*)(uintptr_t)${a}->d[${i}])->n;')
				g.b.writeln('  if (${a}->n > 1) ${ln} += ${sp}->n * (${a}->n - 1);')
				g.b.writeln('  ${r} = (cxs*)cxn_alloc(ctx, 16 + ${ln}); if (!${r}) return 1;')
				g.b.writeln('  { uint8_t* d_ = (uint8_t*)(${r} + 1); int64_t o_ = 0;')
				g.b.writeln('    for (${i} = 0; ${i} < ${a}->n; ${i}++) { cxs* s_ = (cxs*)(uintptr_t)${a}->d[${i}]; if (${i} && ${sp}->n) { memcpy(d_ + o_, ${sp}->p, (size_t)${sp}->n); o_ += ${sp}->n; } if (s_->n) { memcpy(d_ + o_, s_->p, (size_t)s_->n); o_ += s_->n; } }')
				g.b.writeln('    ${r}->n = ${ln}; ${r}->p = d_; }')
				return r, nty(.str)
			}
		}
		'sum' {
			if vs.len == 1 && ts[0].k == .arr && (ts[0].elem.k == .f64_ || ts[0].elem.k == .i64_) {
				et := ts[0].elem
				r := g.t(et)
				ii := g.t(nty(.i64_))
				src := g.t(ts[0])
				g.b.writeln('  ${src} = ${vs[0]}; ${r} = 0;')
				if et.k == .f64_ {
					// the walker's sum of an empty sequence is the int 0, not
					// 0.0: an empty float sequence leaves the call to the
					// compiled tree
					g.b.writeln('  if (${src}->n == 0) return 1;')
					// RULING SUM-270 (a): fixed blocks of 65,536 items, each from 0.0, their sums
					// added in order (sum_blocks.v)
					bs := g.t(nty(.f64_))
					be := g.t(nty(.i64_))
					g.b.writeln('  for (${ii} = 0; ${ii} < ${src}->n; ) { ${be} = ${ii} + ${sum_block_rows}; if (${be} > ${src}->n) ${be} = ${src}->n; ${bs} = 0; for (; ${ii} < ${be}; ${ii}++) { ${bs} += cxn_f(${src}->d[${ii}]); } ${r} += ${bs}; }')
				} else {
					g.b.writeln('  for (${ii} = 0; ${ii} < ${src}->n; ${ii}++) { if (cxn_add_ovf(${r}, (int64_t)${src}->d[${ii}], &${r})) return 1; }')
				}
				return r, et
			}
			if vs.len == 1 && ts[0].k == .arr && !isnil(ts[0].elem) && ts[0].elem.k == .opq {
				// a sum over opaque items (cx-core-code#270: a [cast CELL :int]
				// the walker holds as a record's field is opaque, as it may be
				// an err — cx-core-code#304): the evaluator's own sum over the
				// whole array at ONE host site (not one per item), its answer
				// opaque; an err item answers the err, which bails as every
				// err answer does
				tv := g.t(ts[0])
				g.b.writeln('  ${tv} = ${vs[0]};')
				return g.gen_host_vals([tv], ts, NHost{
					bname: 'sum'
					tys:   ts
					rt:    nty(.opq)
				})
			}
		}
		'string' {
			// an int's decimal text is written in place, as a [?str] hole
			// renders it (gen_str), and a string is its own text — no host
			// call (cx-examples#301: sql-roundtrips' key-of, [$string [+ 1 …]],
			// crossed to the evaluator and back on each of 200,000 calls)
			if vs.len == 1 && ts[0].k == .i64_ {
				if 'i64' !in g.helpers {
					g.helpers['i64'] = true
					g.sdecl << 'static int64_t cxn_i64_len(int64_t v) { uint64_t m = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v; int64_t n = v < 0 ? 2 : 1; while (m >= 10) { m /= 10; n++; } return n; }'
					g.sdecl << 'static int64_t cxn_i64_put(uint8_t* d, int64_t v) { uint8_t b[24]; int64_t k = 0, o = 0; uint64_t m = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v; do { b[k++] = (uint8_t)(48 + m % 10); m /= 10; } while (m); if (v < 0) d[o++] = 45; while (k) d[o++] = b[--k]; return o; }'
				}
				iv := g.t(ts[0])
				ln := g.t(nty(.i64_))
				r := g.t(nty(.str))
				g.b.writeln('  ${iv} = ${vs[0]}; ${ln} = cxn_i64_len(${iv});')
				g.b.writeln('  ${r} = (cxs*)cxn_alloc(ctx, (int64_t)sizeof(cxs) + ${ln}); if (!${r}) return 1;')
				g.b.writeln('  { uint8_t* d_ = (uint8_t*)(${r} + 1); cxn_i64_put(d_, ${iv}); ${r}->n = ${ln}; ${r}->p = d_; }')
				return r, nty(.str)
			}
			if vs.len == 1 && ts[0].k == .str {
				return vs[0], ts[0]
			}
			// cx-private#1972: [$string X] of any other native shape — the
			// evaluator's own builtin (invoke_builtin, as the compiled tree's
			// call_b), its answer a string
			if vs.len == 1 {
				tv := g.t(ts[0])
				g.b.writeln('  ${tv} = ${vs[0]};')
				return g.gen_host_vals([tv], ts, NHost{
					bname: 'string'
					tys:   ts
					rt:    nty(.str)
				})
			}
		}
		else {}
	}
	if ts.any(it.k == .opq) && builtin_fn_name(name) {
		// a builtin (or the module verb forwarding to it) over an opaque
		// value (cx-private#1976: `[$map:put $m …]` over an empty map): the
		// compiled tree's invoke_builtin through ctx->hcall, its answer opaque
		mut tvs := []string{}
		for i, v in vs {
			tv := g.t(ts[i])
			g.b.writeln('  ${tv} = ${v};')
			g.pass_fresh(tv, v)
			tvs << tv
		}
		// the answer's shape where the builtin fixes it (cx-private#1982: a
		// count is an int, a [not …] a bool — read natively, so arithmetic and
		// conditions over them stay native); any other answer travels opaque. A
		// value that does not take the shape leaves the call to the compiled
		// tree (native_host_call's to_native)
		hrt := match name {
			'count' { nty(.i64_) }
			'not' { nty(.bool_) }
			'idiv', 'mod', 'abs', 'min', 'max' { if ts.any(it.k == .opq && it.num) { nty_num() } else { nty(.opq) } }
			else { nty(.opq) }
		}
		// idiv over a bigint: the compiled tree's limb lane, a dividend its
		// kid owns handed back once the quotient is out (compiled_big_idiv)
		bown := name == 'idiv' && kids.len == 2 && ts.any(it.k == .opq && it.num)
		if bown {
			g.b.writeln('  /* cxn bop */')
		}
		return g.gen_host_vals(tvs, ts, NHost{
			bname: name
			own:   if bown { g.op_owns_kids(kids) } else { []bool{} }
			tys:   ts
			rt:    hrt
		})
	}
	if !builtin_is_impure(name) && name != 'env-stack'
		&& ts.all(it.k in [.i64_, .f64_, .bool_, .str, .opq]) {
		// any other pure builtin over scalars, strings and opaque values no arm
		// above takes (a tree, a record or a collection stays refused; census item
		// D, cx-private#2047: `str-join` over regex-redux's opaque counts): a
		// 'bfn' host site, the walker's entry by name
		mut tvs := []string{}
		for i, v in vs {
			tv := g.t(ts[i])
			g.b.writeln('  ${tv} = ${v};')
			g.pass_fresh(tv, v)
			tvs << tv
		}
		return g.gen_host_vals(tvs, ts, NHost{
			kind: 'bfn'
			name: name
			tys:  ts
			rt:   native_bfn_rt(name)
		})
	}
	return g.fail()
}

// loop_hoist_ints reads once, before the head of [?loop] N (its names of
// shapes TYPES), each opaque name the loop compares with one of its int names
// and never binds: n-body's [?loop [= $k 0] … [?if [= $k $n] …]], main inlined
// into run.cx's top-level form, where $n is [$str:to-int …]'s answer and
// travels opaque — the comparison was the evaluator's '=' at a host site on
// every round, 500,000 host calls at n=500000 (cx-private#2047: TRAIN 208's
// n-body 40 -> 85 ms). The name is read at an 'id' site in the int shape (a
// value of another shape leaves the run, as at a [continue]); its reads in
// the loop take that int (NGen.lint), its own slot keeps the opaque value.
fn (mut g NGen) loop_hoist_ints(n &CN, types []&NTy) {
	if n.kids.len == 0 || !g.ok {
		return
	}
	body := n.kids[n.kids.len - 1]
	mut ints := []int{}
	for i, s in n.slots {
		if i < types.len && types[i].k == .i64_ {
			ints << s
		}
	}
	if ints.len == 0 {
		return
	}
	mut cands := []int{}
	cn_int_cmp_names(body, ints, n.slots, mut cands)
	if cands.len == 0 {
		return
	}
	mut bound := []int{}
	cn_slots_bound(body, mut bound)
	for o in cands {
		abs := o + g.soff
		if o in bound || abs in g.lint || o in g.plit {
			continue
		}
		t := g.sty(o) or { continue }
		if t.k != .opq || t.errv || t.merr {
			continue
		}
		ov := g.t(t)
		g.b.writeln('  ${ov} = ${g.read_slot(o, t)};')
		v, vt := g.gen_host_vals([ov], [t], NHost{
			kind: 'id'
			tys:  [t]
			rt:   nty(.i64_)
		})
		if !g.ok || vt.k != .i64_ {
			return
		}
		iv := g.t(vt)
		g.b.writeln('  ${iv} = ${v};')
		g.lint[abs] = iv
	}
}

// cn_int_cmp_names collects into OUT the slots below N that a comparison
// ([= …], [!= …], [< …], [<= …], [> …], [>= …]) reads beside one of the
// slots INTS — a loop's int names; never one of the loop's own names (LOOP)
fn cn_int_cmp_names(n &CN, ints []int, loop []int, mut out []int) {
	if isnil(n) {
		return
	}
	if n.k == .op && n.kids.len == 2 && n.name in ['=', '!=', '<', '<=', '>', '>=']
		&& n.kids[0].k == .local && n.kids[1].k == .local {
		a := n.kids[0].slot
		b := n.kids[1].slot
		if a in ints && b !in loop && b !in out {
			out << b
		} else if b in ints && a !in loop && a !in out {
			out << a
		}
	}
	for k in n.kids {
		cn_int_cmp_names(k, ints, loop, mut out)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			cn_int_cmp_names(st.expr, ints, loop, mut out)
			cn_int_cmp_names(st.skip, ints, loop, mut out)
			cn_int_cmp_names(st.chunk, ints, loop, mut out)
		}
		cn_int_cmp_names(n.fr.yield, ints, loop, mut out)
	}
}

// cn_slots_bound collects the slots a binder below N writes: a [?let]'s or a
// [?loop]'s names, a comprehension step's, a [?fn] value's parameters
fn cn_slots_bound(n &CN, mut out []int) {
	if isnil(n) {
		return
	}
	if n.k in [.let_, .loop_] {
		out << n.slots
	}
	out << n.c.pslots
	for k in n.kids {
		cn_slots_bound(k, mut out)
	}
	if !isnil(n.c.fbody) {
		cn_slots_bound(n.c.fbody, mut out)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			out << st.slots
			cn_slots_bound(st.expr, mut out)
			cn_slots_bound(st.skip, mut out)
			cn_slots_bound(st.chunk, mut out)
		}
		cn_slots_bound(n.fr.yield, mut out)
	}
}

// gen_call_d inlines a call of a compiled pure def: its parameters become
// fresh slots, its body is generated in place. A recursive or deep chain, an
// impure or typed-return callee, or a callee outside the subset fails.
// host_name notes a call name a hosted function makes at depth 0: a frame
// binding of it shadows the builtin or def (CRun's call_b / call_d bail)
fn (mut g NGen) host_name(name string) {
	if g.depth == 0 && !isnil(g.host) {
		if binding_shadows_def(g.host, name, g.ds) {
			g.nok()
			return
		}
		if name !in g.hnames {
			g.hnames << name
		}
	}
}

fn (mut g NGen) gen_call_d(n &CN) (string, &NTy) {
	if n.c.keys.len > 0 {
		// a labelled call (cx-private#1979) stays the compiled tree's
		g.why = 'call_d ${n.name}: a labelled call'
		return g.fail()
	}
	if isnil(g.ds) || n.name in g.ds.bindings {
		return g.fail()
	}
	g.host_name(n.name)
	if !g.ok {
		return g.fail()
	}
	if n.cxf && isnil(scope_closure_ptr(g.ds, n.name)) {
		// cx:parse / canonical / serialize / hash by the cx module's own
		// prefix (cx-private#2048): no def answers the name, so the compiled
		// tree's own call (exec_call_cx_free) runs at a 'cn' host site: a
		// parsed document opaque, carried by index; the text canonical,
		// serialize and hash write read back as a string (an answer that is
		// not one leaves the call to the compiled tree)
		if !cx_prefix_is_stdlib(g.prog) {
			return g.fail()
		}
		crt := if n.name == 'cx:parse' { nty(.opq) } else { nty(.str) }
		if n.c.keys.len == 0 {
			// the arguments in native code, then the walker's entry by name at a
			// 'bfn' host site (exec_call_cx_free's own call): an effect inside an
			// argument (an env:var in the parsed text's [?str] hole) is this
			// unit's 'eff' site in source order, never a compiled-tree node run
			// after an earlier effect (cx-private#2048, the effects seam)
			sp := g.snap()
			nf := g.neff
			vals, tys := g.gen_eff_args(n)
			if g.ok {
				return g.gen_host_vals(vals, tys, NHost{
					kind: 'bfn'
					name: n.name
					tys:  tys
					rt:   crt
				})
			}
			g.undo(sp)
			g.neff = nf
		}
		return g.gen_cn_host_rt(n, crt)
	}
	if idx := n.name.index(':') {
		// as compiled_member_ok: never a cx-stdlib/cx member that reads the
		// caller's frame (cx:parse and cx:canonical read none)
		if isnil(g.prog) {
			return g.fail()
		}
		mut st := unsafe { g.prog }
		m := st.module_alias_get(n.name[..idx]) or { return g.fail() }
		if cx_stdlib_module(m) && !cx_member_frame_free(n.name) {
			return g.fail()
		}
	}
	// cx-private#1934: through the defining scope's alias for a QName (an
	// imported member is no copy in the scope's table any more)
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) {
		if !n.name.contains(':') && !n.cxf && !builtin_is_impure(n.name) {
			// a pure builtin of the stdlib chain the scope binds no def for
			// (`str-to-int` in strings' to-int; census item D,
			// cx-private#2047): a 'bfn' host site, the walker's entry — but an
			// item consumer over a comprehension whose yield may keep an err
			// ([$str-join [?for … [yield [$io:read-file …]]] …]) reads the
			// kept items as gen_builtin's kept consumer does
			// (https://github.com/cx-home/cx-core-code/issues/305 piece 2, kjoin)
			if g.keepw == 0 && n.name in ['first', 'last', 'nth', 'str-join', 'sum'] && n.kids.len >= 1
				&& n.kids[0].k == .for_ && !isnil(n.kids[0].fr) && g.yield_may_keep(n.kids[0].fr) {
				sp := g.snap()
				nf := g.neff
				r, t := g.gen_builtin(n.name, n.kids)
				if g.ok {
					return r, t
				}
				g.undo(sp)
				g.neff = nf
			}
			return g.gen_bfn_call(n)
		}
		return g.fail()
	}
	cl := *clp
	// cx-private#2047 (the design §1): an impure callee inlines as a pure one
	// does, its effect calls 'eff' host sites of this unit in source order;
	// one the native code does not inline (a declared answer, a forwarder or
	// registered builtin, a recursion, a capture) is called as the walker
	// calls it, at an 'eff' host site of its own
	eff_cl := (cl.declared_impure || cl.has_effects) && !cl.is_idempotent && !cl.is_memo
	// a command (`[effects …]`) is never inlined: its call is the walker's own,
	// which narrows the body to the declared set (code.md §12.2.7) — inlined,
	// its effect sites would act under the caller's set
	if eff_cl && (cl.has_effects || g.depth >= 6 || cl.returns_type != '' || isnil(cl.compiled())
		|| isnil(cl.compiled().root) || cl.captured_len() > 0
		|| cl.compiled().nparam != n.kids.len || voidptr(cl.compiled()) == g.root
		|| voidptr(cl.compiled()) in g.inl || cl.fwd_native() != '' || cl.builtin_name != ''
		|| cl.partial_target().len > 0 || cl.operator_head() != '') {
		return g.gen_eff_def(n)
	}
	if !isnil(cl.compiled()) && voidptr(cl.compiled()) == g.root && !cl.declared_impure
		&& !cl.has_effects && !cl.is_idempotent && !cl.is_memo && cl.returns_type == ''
		&& cl.captured_len() == 0 && n.kids.len == g.rsig.len {
		return g.gen_self_call(n)
	}
	if cl.builtin_name != '' && cl.partial_target().len == 0 && cl.operator_head() == '' {
		// a module verb registered as its builtin (`math:sqrt` is `sqrt`):
		// invoke_builtin_closure_l answers the builtin's own call
		return g.gen_builtin(cl.builtin_name, n.kids)
	}
	if n.fstr == 2 && n.kids.len == 3 && !cl.declared_impure && !cl.has_effects && !cl.is_idempotent
		&& !cl.is_memo && cl.captured_len() == 0
		&& closure_forward_target_of(clp, true) == 'str-translate'
		&& !n_shadowed(cl.defining_scope, 'str-translate') {
		// a translate over a reverse over a replace written in place (strings:
		// translate forwards its rest parameter, so it is no native_forward_target
		// and its call was the def's own through the evaluator): ONE host site,
		// the replace's text reversed and translated in its own buffer (gen_fstr);
		// any other shape keeps the three calls
		ok, fr, ft := g.gen_fstr(n)
		if ok {
			return fr, ft
		}
	}
	if !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
		&& cl.captured_len() == 0 && cl.params.len == n.kids.len {
		if tgt := native_forward_target(&cl) {
			// str-join: `str:join` forwards to the strings module's verb
			// (cx-private#1934 s2b: fasta's wrapped lines, k-nucleotide's,
			// regex-redux's and reverse-complement's joins over S[s])
			if !n_shadowed(cl.defining_scope, tgt) && tgt == 'arr-put' {
				// the array written in place: this call's own (a put nested in
				// a put) or a fold's accumulator the fold owns (reduce_fold)
				fresh := n.kids.len == 3 && ((n.kids[0].k == .call_d && n.kids[0].name == n.name)
					|| (g.owned.len > 0 && n.kids[0].k == .local && (n.kids[0].slot + g.soff) in g.owned))
				rp := g.rip_puts[voidptr(n)] or { NRipPut{} }
				if fresh && !isnil(rp.fold) && rp.fold in g.rip_on && n.kids[2].k == .map_ {
					return g.gen_rip_put(n)
				}
				vs, ts := g.gen_args(tgt, n.kids)
				if !g.ok {
					return g.fail()
				}
				return g.gen_arr_put(vs, ts, fresh)
			}
			if !n_shadowed(cl.defining_scope, tgt) && tgt in ['math-floor-div', 'math-floor-mod'] {
				// cx-stdlib/math's floor-div / floor-mod over two ints: the
				// int lane in place (gen_builtin, cx-private#2047); any other
				// operands keep the def's call as below (its noted shape)
				sp := g.snap()
				nf, nc := g.neff, g.ncatch
				fr, ft := g.gen_builtin(tgt, n.kids)
				if g.ok && ft.k == .i64_ {
					return fr, ft
				}
				g.undo(sp)
				g.neff, g.ncatch = nf, nc
			}
			if !n_shadowed(cl.defining_scope, tgt) && tgt == 'str-slice' && n.kids.len == 3 {
				// cx-stdlib/strings' slice over a string and two ints: native
				// code in place (gen_builtin's arm, cx-private#2052); any other
				// operands keep the def's call as below
				sp := g.snap()
				nf, nc := g.neff, g.ncatch
				fr, ft := g.gen_builtin(tgt, n.kids)
				if g.ok && ft.k == .str && g.b.after(sp.blen).contains('/* cxn str-slice */') {
					return fr, ft
				}
				g.undo(sp)
				g.neff, g.ncatch = nf, nc
			}
			if !n_shadowed(cl.defining_scope, tgt) && tgt in ['str-starts-with', 'str-ends-with']
				&& n.kids.len == 2 {
				// a prefix / suffix test of two strings: native code in place
				// (https://github.com/cx-home/cx-private/issues/2121: dna's two
				// predicates were the def's call through the evaluator, twice a
				// line); any other operands keep the def's call below
				sp := g.snap()
				nf, nc := g.neff, g.ncatch
				av, at := g.gen(n.kids[0])
				if g.ok && at.k == .str {
					ta := g.t(at)
					g.b.writeln('  ${ta} = ${av};')
					bv, bt := g.gen(n.kids[1])
					if g.ok && bt.k == .str {
						tb := g.t(bt)
						g.b.writeln('  ${tb} = ${bv};')
						rb := g.t(nty(.bool_))
						off := if tgt == 'str-starts-with' { '' } else { ' + (${ta}->n - ${tb}->n)' }
						g.b.writeln('  ${rb} = ${ta}->n >= ${tb}->n && (${tb}->n == 0 || memcmp(${ta}->p${off}, ${tb}->p, (size_t)${tb}->n) == 0);')
						return rb, nty(.bool_)
					}
				}
				g.undo(sp)
				g.neff, g.ncatch = nf, nc
			}
			if !n_shadowed(cl.defining_scope, tgt) && tgt == 'str-join' && n.kids.len == 2 {
				// a join of a [?take-while] / [?drop-while] / [?drop] chain over
				// lines: ONE native loop (gen_ljoin, cx-private#2121); any other
				// source keeps the join below
				lok, lr, lt := g.gen_ljoin(n, 0, unsafe { nil })
				if lok {
					return lr, lt
				}
				if !g.ok {
					return g.fail()
				}
			}
			if !n_shadowed(cl.defining_scope, tgt) && (builtin_fn_name(tgt)
				|| tgt in ['arr-size', 'arr-get', 'arr-reverse', 'arr-subarray', 'arr-join', 'arr-windows', 'str-join', 'str-length', 'map-get']) {
				return g.gen_builtin(tgt, n.kids)
			}
			if tgt == 'bytes-to-string-utf8' && !n_shadowed(cl.defining_scope, tgt)
				&& (isnil(g.cap) || tgt !in *g.cap) {
				// bytes:to-string-utf8 forwards to the bytes builtin: its call at
				// the builtin's 'bfn' site, its answer a string (native_bfn_rt).
				// The def's call read in its declared string answer is a call
				// through the evaluator that may leave the run, so a unit with an
				// effect call (a chunk read) was generated once more with every
				// def call opaque, and a [?let] holding the chunk's string skipped
				// its opaque pack: reverse-complement's letters kept each level's
				// bytes image to the outermost return
				// (https://github.com/cx-home/cx-private/issues/2052)
				sp := g.snap()
				nf := g.neff
				g.host_name(tgt)
				if g.ok {
					vals, tys := g.gen_eff_args(n)
					if g.ok {
						return g.gen_host_vals(vals, tys, NHost{
							kind: 'bfn'
							name: tgt
							tys:  tys
							rt:   native_bfn_rt(tgt)
						})
					}
				}
				g.undo(sp)
				g.neff = nf
				g.ok = true
			}
			if g.opq_hosts && tgt == 'str-split' && !n_shadowed(cl.defining_scope, tgt) {
				// str:split over two strings in a unit with an effect call
				// (cx-private#2048 piece 3, arm-cx.cx's load): the narrowing of
				// cx-private#2055 would read its call through the evaluator
				// opaque, and a [?for] over it leaves native code. The strings
				// builtin's own call at a 'bfn' host site instead: over two
				// strings str-split always answers a sequence of strings, so the
				// site leaves the run only on an error, never on its shape
				sp := g.snap()
				nf := g.neff
				vals, tys := g.gen_eff_args(n)
				if g.ok && tys.len == 2 && tys.all(it.k == .str) {
					return g.gen_host_vals(vals, tys, NHost{
						kind: 'bfn'
						name: tgt
						tys:  tys
						rt:   &NTy{
							k:     .arr
							elem:  nty(.str)
							array: false
						}
					})
				}
				g.undo(sp)
				g.neff = nf
			}
		}
	}
	if !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
		&& cl.captured_len() == 0 && cl.returns_type != '' && cl.partial_target().len == 0
		&& cl.operator_head() == '' && cl.builtin_name == '' {
		if rt := native_returns_ty(cl.returns_type) {
			// a declared union answer (str:to-int's [or int bigint [sequence
			// int]]) travels opaque, unless the def's noted answer is a plain
			// scalar: then it is read in that shape, and an answer outside it
			// bails the call (cx-private#1934: binary-trees' N read through
			// str:to-int made main's ints hosted at its top-level form)
			if rt.k == .opq {
				rh := g.rhint_of(cl, n.name)
				if !isnil(rh) && !rh.errv && rh.k in [.i64_, .f64_, .str, .bool_] {
					return g.gen_host_call(n, rh, native_is_bytes_pack(&cl))
				}
			}
			if n.kids.len == 1 && n.kids[0].k == .seq && n.kids[0].kids.len == 1
				&& n.kids[0].c.kinds.len == 1 && n.kids[0].c.kinds[0] == 'splice'
				&& native_is_bytes_concat(&cl) {
				// [$bytes:concat ([?splice X])]: X a native collection of opaque rows (a [par]
				// map's) is handed to the concat's own site as it is (gen_spliced, NGen.bcat)
				g.bcat = voidptr(n.kids[0])
			}
			return g.gen_host_call(n, rt, native_is_bytes_pack(&cl))
		}
	}
	if !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
		&& cl.returns_type == '' && !isnil(cl.compiled()) && !isnil(cl.compiled().root)
		&& cl.captured_len() == 0 && cl.compiled().nparam == n.kids.len
		&& cl.partial_target().len == 0 && cl.operator_head() == '' && cl.builtin_name == ''
		&& !isnil(g.rhint_of(cl, n.name)) && !isnil(g.subs)
		&& cn_calls_name(cl.compiled().root, n.name) {
		// a recursive pure def: a sibling C function of this unit, called
		// directly (cx-private#2006: binary-trees' tree and check were
		// inlined one level and then called through the evaluator, each tree
		// converted to nodes and back at every call)
		sr, srt := g.gen_sub_call(n, &cl) or { '', nty(.never) }
		if srt.k != .never {
			return sr, srt
		}
	}
	if !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
		&& cl.returns_type == '' && !isnil(cl.compiled()) && !isnil(cl.compiled().root)
		&& cl.captured_len() == 0 && cl.compiled().nparam == n.kids.len
		&& cl.partial_target().len == 0 && cl.operator_head() == '' && cl.builtin_name == ''
		&& (g.depth >= 6 || voidptr(cl.compiled()) in g.inl) {
		// a recursive pure def (fannkuch-redux's tally, cx-private#1995): the
		// first call is inlined, a call of it again inside goes to the
		// evaluator (compiled_call_closure, the callee's own native function
		// when it has one), its answer read in the callee's noted shape —
		// opaque when none is noted yet
		rh := g.rhint_of(cl, n.name)
		return g.gen_host_call(n, if isnil(rh) { nty(.opq) } else { rh }, false)
	}
	if g.depth >= 6 || ((cl.declared_impure || cl.has_effects) && !eff_cl) || cl.is_idempotent
		|| cl.is_memo || cl.returns_type != '' || isnil(cl.compiled()) || isnil(cl.compiled().root)
		|| cl.captured_len() > 0 || cl.compiled().nparam != n.kids.len {
		if g.why == '' {
			fw := native_forward_target(&cl) or { 'none' }
			mut bk := ''
			if cl.body().len > 0 {
				bk = cl.body()[0].type_name()
				if cl.body()[0] is cx.ProgramCall {
					bc := cl.body()[0] as cx.ProgramCall
					bk += ' ${bc.name} explicit=${bc.explicit_call()} args=${bc.args().map(it.type_name())}'
				}
			}
			g.why = 'call_d ${n.name}: callee impure=${cl.declared_impure} effects=${cl.has_effects} returns=${cl.returns_type} compiled=${!isnil(cl.compiled())} captured=${cl.captured_len()} fwd=${fw} params=${cl.params} specs=${cl.param_specs.len} body=${bk}'
		}
		return g.fail()
	}
	if native_fold_fuse_on && !eff_cl && n.kids.len == 1 {
		// a def that only folds its one list, called on a comprehension: one
		// loop holding the folds (gen_fold_fuse, cx-private#2120 S11a)
		fr, frt := g.gen_fold_fuse(n, &cl) or { '', nty(.never) }
		if frt.k != .never {
			return fr, frt
		}
	}
	mut vals := []string{}
	mut tys := []&NTy{}
	// a [?fn] literal argument, or a parameter holding one, is no value here:
	// the callee's parameter holds it and a call of it is inlined (census
	// item J, cx-private#2047)
	mut lamk := map[int]NLam{}
	mut afresh := map[int]bool{}
	mut afj := map[int]NFj{}
	for i, kid in n.kids {
		if kid.k == .iter_ && kid.name == 'fn_val' && kid.c.asts.len == 1 {
			lamk[i] = NLam{
				cn:   kid
				soff: g.soff
				ds:   g.ds
			}
		} else if kid.k == .local {
			if lam := g.lams[kid.slot + g.soff] {
				lamk[i] = lam
			}
		}
		if i in lamk {
			vals << '0'
			tys << nty(.opq)
			continue
		}
		g.fresh_join = unsafe { nil }
		g.fj = NFj{}
		v, t := g.gen_call_arg(kid, cl.compiled().root, i)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		if native_loop_inplace_on && !isnil(g.fresh_join) {
			// the argument's answer is that join's new array (its value by
			// the program's shape: the join, or a def whose body it is)
			if q := lip_join_seq(kid, g.ds, 0) {
				if q == g.fresh_join {
					afresh[i] = true
					afj[i] = g.fj
				}
			}
		}
		g.fj = NFj{}
		g.fresh_join = unsafe { nil }
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		vals << tv
		tys << t
	}
	g.narrow_all(mut vals, mut tys)
	if !native_no_errv(tys) {
		g.why = 'call_d ${n.name}: an err argument'
		return g.fail()
	}
	// the generation state before the inline: a callee whose body leaves the
	// native subset is called through the evaluator instead (cx-private#1996)
	snap_b := g.b.len
	snap_st := g.st.clone()
	snap_frees := g.frees.len
	snap_ftys := g.ftys.len
	snap_fslot := g.fslot.clone()
	snap_hosts := g.hosts.len
	snap_kops := g.kops
	snap_selfs := g.selfs
	snap_why := g.why
	snap_neff := g.neff
	snap_ncatch := g.ncatch
	// the callee's slots sit above every slot used so far
	saved_off := g.soff
	saved_ds := g.ds
	saved_loops := g.loops.clone()
	base := g.nslots
	g.soff = base
	g.nslots = base + cl.compiled().nslots
	g.ds = cl.defining_scope
	g.depth++
	g.inl << voidptr(cl.compiled())
	g.odef = true
	g.loops = []NLoop{}
	// a parameter bound to a fold's owned accumulator is the accumulator in
	// the callee (reduce_fold); the argument reads count as accepted once
	// the inline stands (a call made through the evaluator keeps them unaccepted)
	no := g.owned.len
	lo0 := g.loop_owned.clone()
	li0 := g.loop_inpl.clone()
	fp0 := g.fresh_par.clone()
	fj0 := g.fpar_fj.clone()
	mut oargs := 0
	saved_lcap := g.lcap.clone()
	g.lcap = map[string]int{}
	for i, v in vals {
		if lam := lamk[i] {
			g.lams[i + g.soff] = lam
			continue
		}
		g.write_slot(i, tys[i], v)
		if g.owned.len > 0 && n.kids[i].k == .local && (n.kids[i].slot + saved_off) in g.owned {
			g.owned << i + g.soff
			oargs++
		}
		if n.kids[i].k == .local {
			lf := g.loop_owned[n.kids[i].slot + saved_off] or { '' }
			if lf != '' {
				// a parameter bound to the loop's own state is that state in
				// the callee (cx-private#2051)
				g.loop_owned[i + g.soff] = lf
			}
			li := g.loop_inpl[n.kids[i].slot + saved_off] or { '' }
			if li != '' {
				// a parameter bound to a name the loop rearranges in place
				// is that name in the callee (cx-private#2120 S1)
				g.loop_inpl[i + g.soff] = li
			} else {
				g.loop_inpl.delete(i + g.soff)
			}
		} else {
			g.loop_inpl.delete(i + g.soff)
		}
		g.fresh_par.delete(i + g.soff)
		g.fpar_fj.delete(i + g.soff)
		if afresh[i] {
			mut lo := NLo{}
			if lo.count(cl.compiled().root, i, cl.defining_scope, 0) == 1 && lo.ok {
				// a new array read once in the callee (cx-private#2120 S1 (4))
				g.fresh_par[i + g.soff] = true
				if fj := afj[i] {
					if fj.at >= 0 {
						g.fpar_fj[i + g.soff] = fj
					}
				}
			}
		}
	}
	// cx-core-code#305 piece 1b: an impure def called as the held value the
	// side err list keeps (NGen.keepn) is inlined here, so the walker's held
	// answer is its body's tail — the held place moves to that tail (through
	// a [?let]'s body), and an err its own call answers is kept beside the
	// items as at the call itself
	skeepn, shnode := g.keepn, g.hnode
	if eff_cl && g.hold > 0 && !isnil(g.keepn) && voidptr(n) == g.keepn && voidptr(n) == g.hnode {
		mut tl := cl.compiled().root
		for tl.k == .let_ && tl.kids.len > 0 {
			tl = tl.kids.last()
		}
		g.keepn = voidptr(tl)
		g.hnode = voidptr(tl)
	}
	r, rt := g.gen(cl.compiled().root)
	g.keepn, g.hnode = skeepn, shnode
	g.lcap = saved_lcap.clone()
	g.owned.trim(no)
	g.loop_owned = lo0.clone()
	g.loop_inpl = li0.clone()
	g.fresh_par = fp0.clone()
	g.fpar_fj = fj0.clone()
	if !g.ok {
		// refused inside the inlined callee: no cache mark (nok)
		g.finl = true
	}
	g.inl.delete_last()
	g.depth--
	g.soff = saved_off
	g.ds = saved_ds
	g.loops = saved_loops
	// an inline that answers an opaque value (offset's [?to-array (…,
	// [?splice …])], read through the evaluator) when the callee's noted
	// answer has a shape: the call goes through the evaluator, its answer
	// read in that shape, so what the caller does with it stays native
	// (n-body's main looped advance over an opaque bodies array: every step
	// through the evaluator, cx-private#1934)
	// Not when every such call is read opaque anyway (NGen.opq_hosts, the
	// unit's second generation): the inline's own opaque answer is kept, its
	// code native (the cx pivots queries' cb-cell over a row's cells, whose
	// own unit declined each cell of another kind: cx-private#2047)
	// an impure callee whose inline brings a catching form into a unit that
	// makes an effect call: the unit would be refused whole at
	// cx-private#2047's rule (gen_unit), its every form on the walker. The
	// callee is called at an 'eff' site of its own instead, the caller stays
	// native and the walker's run of the callee is named by its def
	// (https://github.com/cx-home/cx-private/issues/2188: since
	// https://github.com/cx-home/cx-core-code/issues/455 compiles a plain
	// element literal, say's [str $x] no longer kept it off the compiled
	// tree, and its [?else] beside [$env:write-line] refused the top-level form)
	if g.ok && eff_cl && g.ncatch > snap_ncatch && g.neff > 0 {
		g.why = 'call_d ${n.name}: an inlined catching form beside an effect call (cx-private#2047)'
		g.nok()
	}
	if g.ok && rt.k == .opq && !rt.errv && !g.opq_hosts {
		nh := g.rhint_of(cl, n.name)
		if !isnil(nh) && nh.k != .opq {
			g.why = 'an opaque answer, noted ${nh.key()}'
			g.nok()
		}
	}
	if !g.ok || rt.k == .never {
		// a callee the native subset does not take whole (spectral-norm's
		// times, [?to-array [?map … [par]]], inlined into ata: cx-private#1996)
		// is called as the evaluator calls it — compiled_call_closure, its own
		// native function when it has one — its answer read in its noted
		// shape (opaque when none is noted); the inline's code is dropped
		if native_trace {
			native_tr('cx-native: call_d ${n.name} through the evaluator (${g.why})')
		}
		if lamk.len > 0 {
			// a lambda argument has no value to hand the evaluator
			return g.fail()
		}
		g.b.go_back_to(snap_b)
		g.st = snap_st.clone()
		g.frees.trim(snap_frees)
		g.ftys.trim(snap_ftys)
		g.fslot = snap_fslot.clone()
		g.hosts.trim(snap_hosts)
		g.kops = snap_kops
		g.selfs = snap_selfs
		g.why = snap_why
		g.neff = snap_neff
		g.ncatch = snap_ncatch
		g.ok = true
		rh := g.rhint_of(cl, n.name)
		if eff_cl {
			// an impure callee the native subset does not take whole: the
			// walker's own call of it, at an 'eff' site (cx-private#2047)
			return g.gen_eff_vals(vals, tys, n, n.name, g.ds, if isnil(rh) {
				nty(.opq)
			} else {
				rh
			})
		}
		return g.gen_host_vals(vals, tys, NHost{
			name: n.name
			ds:   g.ds
			tys:  tys
			rt:   if isnil(rh) { nty(.opq) } else { rh }
		})
	}
	g.own_ok += oargs
	tv := g.t(rt)
	g.b.writeln('  ${tv} = ${r};')
	return tv, rt
}

// CX_NATIVE_FOLD_FUSE=0: a def that only folds its list is called on the
// list its comprehension argument builds, as before (cx-private#2120 S11a)
const native_fold_fuse_on = os.getenv('CX_NATIVE_FOLD_FUSE') != '0'

// NFold: a fused fold call (gen_fold_fuse) — the argument comprehension
// (fr), each fold's builtin (ops: sum / max / min), its node in the callee's
// record (nodes), its yield over the item (ys) and the item's slot (tslot,
// callee-relative); the accumulators and the items' count; the callee's
// frame (soff, ds); done: gen_for folded the comprehension
@[heap]
struct NFold {
mut:
	fr    voidptr
	ops   []string
	nodes []&CN
	ys    []&CN
	tslot []int
	accs  []string
	cnt   string
	soff  int
	ds    &Scope = unsafe { nil }
	done  bool
}

// fold_fuse_shape: CL's body is a record literal whose every value is
// [$sum / $max / $min [?for [in $t $list] [yield E]]] over its one parameter
// (E reads the item, never the list), and KID is a plain unbounded sequence
// comprehension — fannkuch-redux's combine over tally's children
// (https://github.com/cx-home/cx-private/issues/2120 S11a)
fn fold_fuse_shape(cl &Closure, kid &CN) ?&NFold {
	if isnil(kid) || kid.k != .for_ || isnil(kid.fr) || kid.fr.yform != .sequence
		|| kid.fr.oform != .sequence || kid.fr.take >= 0 || kid.fr.ptake >= 0 || isnil(kid.fr.yield) {
		return none
	}
	cd := cl.compiled()
	if isnil(cd) || isnil(cd.root) || cd.nparam != 1 || cl.params.len != 1 {
		return none
	}
	root := cd.root
	if root.k != .map_ || root.kids.len == 0 || root.c.keys.len != root.kids.len {
		return none
	}
	mut fd := &NFold{
		fr: voidptr(kid.fr)
	}
	for c in root.kids {
		if isnil(c) || c.k != .call_b || c.name !in ['sum', 'max', 'min'] || c.kids.len != 1
			|| isnil(c.kids[0]) || c.kids[0].k != .for_ || isnil(c.kids[0].fr) {
			return none
		}
		if !isnil(cl.defining_scope) && (c.name in cl.defining_scope.closures
			|| c.name in cl.defining_scope.bindings) {
			return none
		}
		fr := c.kids[0].fr
		if fr.yform != .sequence || fr.oform != .sequence || fr.take >= 0 || fr.ptake >= 0
			|| isnil(fr.yield) || fr.steps.len != 1 {
			return none
		}
		st := fr.steps[0]
		if st.kind != .gen || isnil(st.expr) || st.expr.k != .local || st.expr.slot != 0
			|| st.slots.len != 1 || !isnil(st.skip) || !isnil(st.chunk) || !isnil(st.bar) {
			return none
		}
		mut total := 0
		mut okn := 0
		if !cn_slot_src_walk(fr.yield, 0, mut total, mut okn) || total > 0 {
			return none
		}
		fd.ops << c.name
		fd.nodes << c
		fd.ys << fr.yield
		fd.tslot << st.slots[0]
	}
	return fd
}

// gen_fold_fuse: the call N of the def CL that only folds its list
// (fold_fuse_shape) over a comprehension argument is ONE loop — the
// comprehension's, each yield's fields folded into one accumulator a fold
// (fold_step: a sum's checked add from 0, a max / min from the first item) —
// then CL's record over the accumulators. No list is built, no item boxed,
// and the round's arena goes back as a sum's (no compaction). A max / min of
// no item leaves the run, as the max arm over an empty array does. Any
// other shape, or a yield whose fields are not native ints, answers none and
// the generation state is as it was (the call inlined as before).
fn (mut g NGen) gen_fold_fuse(n &CN, cl &Closure) ?(string, &NTy) {
	mut fd := fold_fuse_shape(cl, n.kids[0]) or { return none }
	sp := g.snap()
	nf, nc := g.neff, g.ncatch
	fd.soff = g.nslots
	g.nslots += cl.compiled().nslots
	fd.ds = cl.defining_scope
	for _ in fd.ops {
		acc := g.t(nty(.i64_))
		g.b.writeln('  ${acc} = 0;')
		fd.accs << acc
	}
	fd.cnt = g.t(nty(.i64_))
	g.b.writeln('  ${fd.cnt} = 0; /* cxn fold fuse */')
	// a fused call inside the yield (a callee inlined there) sets its own:
	// this one's comes back after the comprehension
	prev_rsink, prev_rfold := g.rsink, g.rfold
	g.rsink = fd.fr
	g.rfold = fd
	_, _ := g.gen(n.kids[0])
	g.rsink, g.rfold = prev_rsink, prev_rfold
	g.sunk = false
	if !g.ok || !fd.done {
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		return none
	}
	g.b.writeln('  /* cxn fold fuse end */')
	if fd.ops.any(it != 'sum') {
		g.b.writeln('  if (${fd.cnt} == 0) return 1;')
	}
	saved_off := g.soff
	saved_ds := g.ds
	saved_loops := g.loops.clone()
	saved_lcap := g.lcap.clone()
	g.soff = fd.soff
	g.ds = fd.ds
	g.depth++
	g.inl << voidptr(cl.compiled())
	g.odef = true
	g.loops = []NLoop{}
	g.lcap = map[string]int{}
	for i, nd in fd.nodes {
		g.presub[voidptr(nd)] = fd.accs[i]
	}
	r, rt := g.gen(cl.compiled().root)
	g.presub = map[voidptr]string{}
	g.lcap = saved_lcap.clone()
	if !g.ok {
		// refused inside the inlined callee: no cache mark (nok)
		g.finl = true
	}
	g.inl.delete_last()
	g.depth--
	g.soff = saved_off
	g.ds = saved_ds
	g.loops = saved_loops
	if !g.ok || rt.k == .never {
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		return none
	}
	if native_trace {
		native_tr('cx-native: call_d ${n.name} fuses its folds into its argument\'s loop')
	}
	tv := g.t(rt)
	g.b.writeln('  ${tv} = ${r};')
	return tv, rt
}

// fold_step: one yield YV of shape YT of the fused fold call FD —
// the item bound to each fold's slot in the callee's frame, the fold's
// yield read (a native int, else the generation fails) and folded
fn (mut g NGen) fold_step(fd &NFold, yv string, yt &NTy) {
	tv := g.t(yt)
	g.b.writeln('  ${tv} = ${yv};')
	so, sds := g.soff, g.ds
	g.soff = fd.soff
	g.ds = fd.ds
	for i, op in fd.ops {
		g.write_slot(fd.tslot[i], yt, tv)
		v, t := g.gen(fd.ys[i])
		if !g.ok || t.k != .i64_ {
			g.nok()
			break
		}
		acc := fd.accs[i]
		if op == 'sum' {
			g.b.writeln('  if (cxn_add_ovf(${acc}, (int64_t)(${v}), &${acc})) return 1;')
		} else {
			cmp := if op == 'max' { '>' } else { '<' }
			x := g.t(nty(.i64_))
			g.b.writeln('  ${x} = ${v};')
			g.b.writeln('  if (${fd.cnt} == 0 || ${x} ${cmp} ${acc}) ${acc} = ${x};')
		}
	}
	g.soff, g.ds = so, sds
	g.b.writeln('  ${fd.cnt}++;')
}

// cn_calls_name: the compiled tree N calls the def NAME (a call_d of it
// anywhere in its kids, its comprehension steps or its yield)
fn cn_calls_name(n &CN, name string) bool {
	if isnil(n) {
		return false
	}
	if n.k == .call_d && n.name == name {
		return true
	}
	for k in n.kids {
		if cn_calls_name(k, name) {
			return true
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if cn_calls_name(st.expr, name) || cn_calls_name(st.skip, name)
				|| cn_calls_name(st.chunk, name) {
				return true
			}
		}
		if cn_calls_name(n.fr.yield, name) {
			return true
		}
	}
	return false
}

// gen_sub_call calls the recursive pure def CL as a sibling C function of
// this unit specialised on the arguments' shapes (generated once per def and
// shapes, NSubs), its answer typed by the def's noted answer. A def the
// sibling cannot take whole (a free name, a host call, an answer that is not
// the noted one) answers none and the generation state is as it was. A flat
// answer (no pointer) releases the arena to a mark taken before the
// arguments: what they built (binary-trees' tree under check) is dead once
// the answer is read.
fn (mut g NGen) gen_sub_call(n &CN, cl &Closure) ?(string, &NTy) {
	rh := g.rhint_of(cl, n.name)
	snap_b := g.b.len
	snap_st := g.st.clone()
	snap_frees := g.frees.len
	snap_ftys := g.ftys.len
	snap_fslot := g.fslot.clone()
	snap_hosts := g.hosts.len
	snap_kops := g.kops
	snap_selfs := g.selfs
	snap_why := g.why
	flat := native_flat_answer(rh)
	mut mk := ''
	if flat >= 0 {
		g.tmp++
		mk = 'mk${g.tmp}'
		g.tdecl << '  int64_t ${mk}[5];'
		g.b.writeln('  ctx->mark(ctx->arena, ${mk});')
	}
	mut encs := []string{}
	mut tys := []&NTy{}
	for kid in n.kids {
		v, t := g.gen(kid)
		if !g.ok || t.k == .never || t.k in [.opq, .tup] || ty_has_opq(t) {
			g.nok()
			break
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		encs << enc(tv, t)
		tys << t
	}
	mut fname := ''
	if g.ok {
		fname = g.sub_fn(cl, n.name, tys, rh) or { '' }
	}
	if !g.ok || fname == '' {
		g.b.go_back_to(snap_b)
		g.st = snap_st.clone()
		g.frees.trim(snap_frees)
		g.ftys.trim(snap_ftys)
		g.fslot = snap_fslot.clone()
		g.hosts.trim(snap_hosts)
		g.kops = snap_kops
		g.selfs = snap_selfs
		g.why = snap_why
		g.ok = true
		return none
	}
	r := g.t(rh)
	g.b.writeln('  { uint64_t ra_[32]; uint64_t ro_ = 0; int rc_;')
	for i, e in encs {
		g.b.writeln('    ra_[${i}] = ${e};')
	}
	g.b.writeln('    if (cxn_depth >= 256) return 1;')
	g.b.writeln('    cxn_depth++; rc_ = ${fname}(ra_, &ro_, ctx); cxn_depth--;')
	g.b.writeln('    if (rc_) return 1;')
	if flat == 0 {
		g.b.writeln('    ctx->release(ctx->arena, ${mk});')
	} else if flat > 0 {
		g.b.writeln('    { uint64_t rv_[${flat}]; memcpy(rv_, (const void*)(uintptr_t)ro_, ${8 * flat}); ctx->release(ctx->arena, ${mk});')
		g.b.writeln('      uint64_t* rp_ = (uint64_t*)cxn_alloc(ctx, ${8 * flat}); if (!rp_) return 1; memcpy(rp_, rv_, ${8 * flat}); ro_ = (uint64_t)(uintptr_t)rp_; }')
	}
	g.b.writeln('    ${r} = ${dec('ro_', rh)}; }')
	return r, rh
}

// sub_fn answers the sibling function of CL over the argument shapes TYS,
// generating it the first time (its name is noted before its body, so a
// recursion through it calls it); none when the def's body is no sibling's
fn (mut g NGen) sub_fn(cl &Closure, name string, tys []&NTy, rh &NTy) ?string {
	cd := cl.compiled()
	mut ks := []string{cap: tys.len}
	for t in tys {
		ks << t.key()
	}
	key := '${u64(voidptr(cd))}|${ks.join(',')}'
	mut subs := g.subs
	if f := subs.names[key] {
		return f
	}
	if subs.n >= 16 {
		return none
	}
	subs.n++
	fname := 'cxn_s${subs.n}'
	subs.names[key] = fname
	mut sg := NGen{
		ds:      unsafe { cl.defining_scope }
		prog:    unsafe { g.prog }
		nslots:  cd.nslots
		root:    voidptr(cd)
		rsig:    tys.clone()
		self_rt: unsafe { rh }
		fid:     g.fid
		helpers: g.helpers.clone()
		fname:   fname
		narg:    '${tys.len}'
		nfree:   '0'
		subs:    subs
	}
	mut pro := strings.new_builder(256)
	for i, t in tys {
		sg.set_sty(i, t)
		pro.writeln('  ${sg.sv(i, t)} = ${dec('a[${i}]', t)};')
	}
	r, rt := sg.gen(cd.root)
	g.fid = sg.fid
	if !sg.ok || rt.k == .never || !ty_eq(rt, rh) || sg.frees.len > 0 || sg.hosts.len > 0 {
		if native_trace {
			native_tr('cx-native: sibling ${name} declined (${sg.why})')
		}
		subs.names.delete(key)
		return none
	}
	for d in sg.sdecl {
		g.sdecl << d
	}
	for k, _ in sg.helpers {
		g.helpers[k] = true
	}
	mut s := strings.new_builder(4096)
	s.writeln('static int ${fname}(const uint64_t* a, uint64_t* out, const cxn_ctx* ctx) {')
	for i in 0 .. sg.nslots {
		s.writeln('  int64_t v${i}_i = 0; double v${i}_f = 0; int v${i}_b = 0; void* v${i}_p = 0;')
	}
	for d in sg.tdecl {
		s.writeln(d)
	}
	s.write_string(pro.str())
	s.write_string(sg.pg_fill(sg.b.str()))
	s.writeln('  { uint64_t res_ = ${enc(r, rt)}; *out = res_; }')
	s.writeln('  return 0;')
	s.writeln('}')
	subs.protos << 'static int ${fname}(const uint64_t* a, uint64_t* out, const cxn_ctx* ctx);'
	subs.defs << s.str()
	if native_trace {
		native_tr('cx-native: sibling ${name} (${ks.join(', ')}) -> ${rt.key()}')
	}
	return fname
}

// gen_host_call hands a pure def of a declared answer back to the evaluator
// (cx-private#1968: the re verbs over a regex or a match, the strings verbs the
// native subset does not take): the arguments in their native shapes, the call
// through ctx->hcall (native_host_call: compiled_call_closure), the answer read
// in the shape its declared type names; any miss leaves for the compiled tree.
// BPACK: the def is bytes:pack (native_is_bytes_pack) — a call over a string
// and a native sequence of ints is marked to pack natively (NHost.bpack).
fn (mut g NGen) gen_host_call(n &CN, rt &NTy, bpack bool) (string, &NTy) {
	mut vals := []string{}
	mut tys := []&NTy{}
	mut bcat := false
	for kid in n.kids {
		g.bcat_hit = false
		v, t := g.gen(kid)
		// the concat's one literal answered its spliced [par] map as the native array
		bcat = g.bcat_hit && n.kids.len == 1 && native_ty_opq_rows(t)
		g.bcat_hit = false
		g.bcat = unsafe { nil }
		if !g.ok || t.k == .never {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		g.pass_fresh(tv, v)
		vals << tv
		tys << t
	}
	return g.gen_host_vals(vals, tys, NHost{
		name:  n.name
		ds:    g.ds
		tys:   tys
		rt:    rt
		bpack: bcat || (bpack && tys.len == 2 && tys[0].k == .str && tys[1].k == .arr && !tys[1].array
			&& (tys[1].mark == '' || tys[1].mark == seq_marker_name) && !isnil(tys[1].elem) && tys[1].elem.k == .i64_)
	})
}

// native_ty_opq_rows: a native collection of opaque items — a spliced [par] map's rows are
// [?to-array] of the map (splice_par_map_as_array: an array), a bare one's the par-iterator
// sequence (nty_par_map_seq); either is the header and words NIn.sink_image_of_rows reads
fn native_ty_opq_rows(t &NTy) bool {
	return !isnil(t) && t.k == .arr && !t.errv && !isnil(t.elem) && t.elem.k == .opq
}

// native_host_bcat: the site is bytes:concat over the literal `([?splice X])`, X a native
// collection of opaque items (a [par] map's rows) handed over as it is (P7 list cut (b),
// https://github.com/cx-home/cx-private/issues/2119) — NHost.bpack with that one argument (a
// pack site has two)
@[inline]
fn native_host_bcat(h &NHost, n i64) bool {
	return h.bpack && n == 1 && h.tys.len == 1 && native_ty_opq_rows(h.tys[0])
}

// native_is_bytes_concat: the closure is bytes:concat — its body the bytes-concat builtin's
// call over its one parameter, the name not shadowed where the def is
fn native_is_bytes_concat(cl &Closure) bool {
	tgt := native_forward_target(cl) or { return false }
	return tgt == 'bytes-concat' && cl.params.len == 1 && !n_shadowed(cl.defining_scope, tgt)
}

// gen_eff_call is an impure native's call (a call_e, cx-private#2047 — the
// design §1): its arguments in their native shapes, then an 'eff' host site,
// the walker's own entry (dispatch_call_fallback) making the call where the
// native code reaches it. A name the capture, the scope or the hosted frame
// binds is not the native's (exec_call_e bails on it): refused.
fn (mut g NGen) gen_eff_call(n &CN) (string, &NTy) {
	if (!isnil(g.ds) && (n.name in g.ds.closures || n.name in g.ds.bindings))
		|| (!isnil(g.cap) && n.name in *g.cap) {
		g.why = 'call_e ${n.name}: a name the scope binds'
		return g.fail()
	}
	g.host_name(n.name)
	if !g.ok {
		return g.fail()
	}
	vals, tys := g.gen_eff_args(n)
	if !g.ok {
		return g.fail()
	}
	return g.gen_eff_vals(vals, tys, n, n.name, unsafe { nil }, nty(.opq))
}

// gen_eff_def is a call of an impure def the native code does not inline
// (cx-private#2047): an 'eff' host site of the def's own call
// (compiled_call_closure — the walker's, or the def's own native function in
// OUT), its answer read in its declared answer's shape (an int, a float, a
// bool or a string unboxed; any other opaque)
fn (mut g NGen) gen_eff_def(n &CN) (string, &NTy) {
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) {
		return g.fail()
	}
	rt := if clp.returns_type != '' {
		native_returns_ty(clp.returns_type) or { nty(.opq) }
	} else {
		nty(.opq)
	}
	if n.kids.len == 2 && n.kids[1].k == .call_d {
		// a write of joined chunks written in place: ONE 'eff' site that makes the
		// texts in blocks it keeps (gen_wjoin); any other shape keeps its sites.
		// (CX_WRITE_JOIN_OWN is read at the site, not here: a built executable
		// generates the units its image holds whatever the run's switches)
		wok, wv, wt := g.gen_wjoin(n, clp, rt)
		if wok {
			return wv, wt
		}
	}
	vals, tys := g.gen_eff_args(n)
	if !g.ok {
		return g.fail()
	}
	return g.gen_eff_vals(vals, tys, n, n.name, g.ds, rt)
}

fn (mut g NGen) gen_eff_args(n &CN) ([]string, []&NTy) {
	mut vals := []string{}
	mut tys := []&NTy{}
	for kid in n.kids {
		v, t := g.gen(kid)
		if !g.ok || t.k == .never {
			g.nok()
			return vals, tys
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		g.pass_fresh(tv, v)
		vals << tv
		tys << t
	}
	return vals, tys
}

// native_env_reads are the impure builtins that only read the process's state:
// its arguments and its environment's variables (a value, a default, a
// presence test; a capability refusal is an err, a missing required variable
// raises — each an error-class leave). None of them changes what a second
// call reads; only an effect that acts does (env:set-var), and that one is
// counted.
const native_env_reads = ['env-argv', 'env-var', 'env-vars', 'env-has-var', 'env-var-or-default',
	'env-var-int', 'env-var-float', 'env-var-bool', 'env-var-required']

// native_eff_reads: the effect call NAME only reads the process's state, so
// running the unit again from its start acts nothing twice — DS nil: the
// builtin called by its own name is one of native_env_reads; DS set: impure
// def NAME (bound in DS) has [$env-argv] as its body (cx-stdlib/env's argv;
// cx-private#1934: every benchmark run.cx's top reads [$nth [$env:argv] 2]
// before it writes) or forwards its own parameters to one of
// native_env_reads (cx-stdlib/env's var, var-or-default, has-var, var-int …;
// cx-private#2047 / cx-private#2055: the cx pivots queries' cb-out reads
// [$env:var-or-default "CB_CK" "0"] beside its checksum's fold)
fn native_eff_reads(name string, ds &Scope) bool {
	if isnil(ds) {
		return name in native_env_reads
	}
	clp := scope_closure_ptr(ds, name)
	if isnil(clp) {
		return false
	}
	body := clp.body()
	if body.len != 1 || body[0] !is cx.ProgramCall {
		return false
	}
	c := body[0] as cx.ProgramCall
	if c.name == 'env-argv' && c.args().len == 0 && c.path().len == 0 {
		return true
	}
	if tgt := native_forward_target(clp) {
		return tgt in native_env_reads && !n_shadowed(clp.defining_scope, tgt)
	}
	return false
}

// native_csv_rows_call: NAME is `PREFIX:rows` with PREFIX an alias of
// cx-stdlib/csv in DS (the program's [?lib 'cx-stdlib/csv' as=PREFIX]) —
// the rows def whose answer over a handle alone is an iterator of records
// of strings (cx-core-code#270)
fn native_csv_rows_call(name string, ds &Scope) bool {
	i := name.last_index(':') or { return false }
	if name[i + 1..] != 'rows' || isnil(ds) {
		return false
	}
	a := scope_alias_of(ds, name[..i]) or { return false }
	return !isnil(a.mod) && a.mod.name == 'cx-stdlib/csv'
}

// gen_eff_vals emits the 'eff' host site of call N (NAME; DS set: an impure
// def's call, else an impure native's) over VALS of shapes TYS, its answer
// read as RT; the site carries the call's position (its span in the compiled
// def the node belongs to), made current while the call runs
fn (mut g NGen) gen_eff_vals(vals []string, tys []&NTy, n &CN, name string, ds &Scope, rt &NTy) (string, &NTy) {
	mut cdp := g.root
	if g.inl.len > 0 {
		cdp = g.inl[g.inl.len - 1]
	}
	mut line, mut col, mut file := 0, 0, 0
	if !isnil(cdp) {
		cd := unsafe { &CompiledDef(cdp) }
		if n.span_id > 0 && n.span_id < cd.spans.len {
			sp := cd.spans[n.span_id]
			if sp.line > 0 && !sp.foreign {
				line, col, file = sp.line, sp.col, sp.file
			}
		}
	}
	// under NGen.hold an opaque answer may be an err, kept as the item
	// (gen_host_vals, NTy.merr)
	rd := native_eff_reads(name, ds)
	if !rd {
		g.neff++
	}
	mut rt1 := rt
	if rt.k == .opq && !rt.errv && rt.osrc == '' && vals.len == 1 && native_csv_rows_call(name, g.ds) {
		// [$csv:rows HANDLE]: the rows' iterator, every cell a string
		// (NTy.osrc; cx-core-code#270)
		rt1 = &NTy{
			k:    .opq
			osrc: 'csvrows'
		}
	}
	for kid in n.kids {
		if kid.k == .local {
			g.pg_take(kid.slot)
		} else if kid.k == .map_ {
			for fk in kid.kids {
				if fk.k == .local {
					g.pg_take(fk.slot)
				}
			}
		}
	}
	return g.gen_host_vals(vals, tys, NHost{
		kind:  'eff'
		rd:    rd
		nores: !isnil(g.nores_node) && g.nores_node == voidptr(n) && rt1.k == .arr
		name:  name
		jname: g.wjn
		ds:    unsafe { ds }
		tys:   tys
		rt:    rt1
		line:  line
		col:   col
		file:  file
	})
}

// NPGive is a [?let]-bound collection's place (NGen.pgs): the slot variable
// that holds it and its shape
struct NPGive {
	v string
	t &NTy = unsafe { nil }
}

// pg_take notes that an 'eff' site takes slot S (relative): the collection
// its [?let] bound, if one is in scope, is converted at its binding
fn (mut g NGen) pg_take(s int) {
	if idx := g.pgp[s + g.soff] {
		if idx !in g.pgu {
			g.pgu << idx
		}
	}
}

// pg_fill answers the unit's C with each place-holder of a taken collection
// replaced by its 'pgive' site's call (a site added to the unit's hosts, its
// answer unread — the site never leaves the run) and every other place-holder
// dropped: a unit with no taken collection is the C it was before
fn (mut g NGen) pg_fill(body string) string {
	if g.pgs.len == 0 {
		return body
	}
	mut out := body
	for i, p in g.pgs {
		mark := '/*cxpg${i}*/\n'
		mut call := ''
		if i in g.pgu && out.contains(mark) {
			id := g.hosts.len
			g.hosts << NHost{
				kind: 'pgive'
				tys:  [p.t]
				rt:   nty(.i64_)
			}
			call = '  { uint64_t pga${i}[1]; uint64_t pgo${i} = 0; pga${i}[0] = ${enc(p.v, p.t)}; (void)ctx->hcall(ctx->hctx, ${id}, pga${i}, 1, &pgo${i}); }\n'
		}
		out = out.replace(mark, call)
	}
	return out
}

// native_bfn_rt: the native shape a pure stdlib builtin's answer takes (an int,
// a string or a bool where the builtin fixes it; any other answer opaque) —
// an answer outside it leaves the call to the compiled tree
fn native_bfn_rt(name string) &NTy {
	return match name {
		'str-to-int', 'str-length', 'str-count', 'str-index-of' {
			nty(.i64_)
		}
		// bytes-to-string-utf8: a string, or an err (invalid UTF-8) that leaves the
		// call to the compiled tree as the strings verbs' errs do — typed opaque, a
		// chunk's string kept its [?let] from packing the chunk's bytes back
		// (https://github.com/cx-home/cx-private/issues/2052, reverse-complement's letters)
		'concat', 'str-translate', 'str-reverse', 'str-replace', 'str-join', 'str-slice', 'str-upper',
		'str-lower', 'str-trim', 'str-repeat', 'str-pad-left', 'str-pad-right', 'bytes-to-string-utf8' {
			nty(.str)
		}
		'str-contains', 'str-starts-with', 'str-ends-with' {
			nty(.bool_)
		}
		else {
			nty(.opq)
		}
	}
}

// gen_bfn_call is a call of a pure builtin of the stdlib chain by name
// (census item D, cx-private#2047): its arguments in their native shapes, then
// a 'bfn' host site — the walker's entry (dispatch_call_fallback), as the
// compiled tree answers the name — its answer read in native_bfn_rt's shape
fn (mut g NGen) gen_bfn_call(n &CN) (string, &NTy) {
	if n.c.keys.len > 0 || (!isnil(g.cap) && n.name in *g.cap) {
		return g.fail()
	}
	g.host_name(n.name)
	if !g.ok {
		return g.fail()
	}
	vals, tys := g.gen_eff_args(n)
	if !g.ok {
		return g.fail()
	}
	return g.gen_host_vals(vals, tys, NHost{
		kind: 'bfn'
		name: n.name
		tys:  tys
		rt:   native_bfn_rt(n.name)
	})
}

// gen_lam_call inlines a call of a parameter that holds a [?fn] literal (census
// item J, cx-private#2047: fasta's `step`, passed from write through
// fold-lines into repeat-lines and random-lines): the literal's body,
// compiled once as a def of its own parameters, is generated in place — its
// parameters fresh slots over the call's arguments, its captured names the
// slots of the body it was written in (NLam.soff, read through lcap), its
// free names read from the scope it was written in
fn (mut g NGen) gen_lam_call(n &CN, lam NLam) (string, &NTy) {
	if g.depth >= 6 || isnil(lam.cn) || lam.cn.c.asts.len != 1 {
		return g.fail()
	}
	fd := lam.cn.c.asts[0]
	if fd !is cx.ProgramDirective {
		return g.fail()
	}
	d := fd as cx.ProgramDirective
	mut lcd := g.lcds[voidptr(lam.cn)] or { unsafe { &CompiledDef(nil) } }
	if isnil(lcd) {
		params, body := extract_params_and_body(d) or { return g.fail() }
		lcd = compile_def_e(params, []ParamSpec{}, body, lam.ds, true)
		if isnil(lcd) || isnil(lcd.root) || lcd.bind {
			g.why = 'call_l: a [?fn] literal outside the compiled subset'
			return g.fail()
		}
		g.lcds[voidptr(lam.cn)] = lcd
	}
	if lcd.nparam != n.kids.len - 1 {
		return g.fail()
	}
	mut vals := []string{}
	mut tys := []&NTy{}
	for kid in n.kids[1..] {
		v, t := g.gen(kid)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		vals << tv
		tys << t
	}
	g.narrow_all(mut vals, mut tys)
	if !native_no_errv(tys) {
		return g.fail()
	}
	saved_lcap := g.lcap.clone()
	saved_off := g.soff
	saved_ds := g.ds
	saved_loops := g.loops.clone()
	mut cap := map[string]int{}
	for i, k in lam.cn.c.keys {
		if i < lam.cn.slots.len {
			cap[k] = lam.cn.slots[i] + lam.soff
		}
	}
	base := g.nslots
	g.soff = base
	g.nslots = base + lcd.nslots
	g.ds = lam.ds
	g.depth++
	g.loops = []NLoop{}
	g.lcap = cap.clone()
	for i, v in vals {
		g.write_slot(i, tys[i], v)
	}
	r, rt := g.gen(lcd.root)
	g.depth--
	g.soff = saved_off
	g.ds = saved_ds
	g.loops = saved_loops
	g.lcap = saved_lcap.clone()
	if !g.ok || rt.k == .never {
		return g.fail()
	}
	tv := g.t(rt)
	g.b.writeln('  ${tv} = ${r};')
	return tv, rt
}

// native_is_bytes_pack: the closure is bytes:pack — its body the bytes-pack
// builtin's call over its two parameters, the name not shadowed where the def
// is (cx-examples#249)
fn native_is_bytes_pack(cl &Closure) bool {
	tgt := native_forward_target(cl) or { return false }
	return tgt == 'bytes-pack' && cl.params.len == 2 && !n_shadowed(cl.defining_scope, tgt)
}

// native_bytes_pack answers [$bytes:pack F V] for a host site marked bpack:
// F the format, V a sequence of ints the native code built, read in place —
// no int node per item (mandelbrot's row: 2,000 a row at 16,000, each garbage
// after the pack; cx-examples#249). The bytes bytes_pack answers for the same
// values (bytes_pack_ints: integer fields and pad bytes, each value inside its
// field's range); none — the evaluator's path, whose answer or err is the
// walker's — for any other format or value, or a V the call was given whole.
fn native_bytes_pack(ni &NIn, args &u64, tys []&NTy) ?cx.Node {
	av := unsafe { args[1] }
	if _ := ni.given_of(av) {
		return none
	}
	hdr := unsafe { &u64(voidptr(av)) }
	n := int(unsafe { hdr[0] })
	fh := unsafe { &u64(voidptr(args[0])) }
	if !isnil(ni.sink) && !isnil(tys[0]) && tys[0].k == .str && !isnil(fh)
		&& i64(unsafe { fh[0] }) > 0 && i64(unsafe { fh[0] }) <= 4096 {
		// F1 (https://github.com/cx-home/cx-private/issues/2119): a [par] worker's row written
		// into its call's image (native_sink_pack); any other row, the paths below
		mut sm := unsafe { &NIn(ni) }
		format := unsafe { (&u8(voidptr(fh[1]))).vstring_with_len(int(fh[0])) }
		if r := native_sink_pack(mut sm, format, unsafe { &i64(voidptr(hdr[1])) }, n) {
			return r
		}
	}
	if ni.pkon && !isnil(tys[0]) && tys[0].k == .str && !isnil(fh) && i64(unsafe { fh[0] }) > 0
		&& i64(unsafe { fh[0] }) <= 4096 {
		// the run takes its packs' blocks again (NIn.px): one block a pack,
		// noted until a host call reads the value; the format read where it
		// lies (no node made of it), its runs read once a run
		mut m := unsafe { &NIn(ni) }
		if isnil(m.px) {
			m.px = &NPk{}
		}
		mut x := m.px
		before := x.pk.reused
		format := unsafe { (&u8(voidptr(fh[1]))).vstring_with_len(int(fh[0])) }
		r := bytes_pack_ints_to(format, unsafe { &i64(voidptr(hdr[1])) }, n, mut x.pk) or {
			return none
		}
		if !isnil(x.pk.last) {
			if x.f.len >= native_pack_fresh_max {
				x.f.delete(0)
				x.fc.delete(0)
			}
			x.f << x.pk.last
			x.fc << x.pk.lcap
		}
		if native_trace {
			native_tr('cx-native: bytes-pack natively ${format} (${n} values)')
			if x.pk.reused != before {
				native_tr('cx-native: pack block taken again')
			}
		}
		return r
	}
	// M4 (https://github.com/cx-home/cx-private/issues/2119): a [par] row's format read where it
	// lies (no string node made of it a row), as the reuse path above reads it
	format := if bytes_row_once_on() && !isnil(tys[0]) && tys[0].k == .str && !isnil(fh)
		&& i64(unsafe { fh[0] }) > 0 && i64(unsafe { fh[0] }) <= 4096 {
		unsafe { (&u8(voidptr(fh[1]))).vstring_with_len(int(fh[0])) }
	} else {
		arg_string(ni.from_native(unsafe { args[0] }, tys[0])) or { return none }
	}
	r := bytes_pack_ints(format, unsafe { &i64(voidptr(hdr[1])) }, n) or { return none }
	if native_trace {
		native_tr('cx-native: bytes-pack natively ${format} (${n} values)')
	}
	return r
}

// native_pack_reuse_on: an impure def's native run takes its packs' blocks
// again (https://github.com/cx-home/cx-private/issues/2052: mandelbrot
// 16000's rows were two collector blocks each, ~1 MB of them dirty between
// two collections whatever the headroom). CX_NATIVE_PACK_REUSE=0: off — each
// pack a buffer and a copy, as before.
const native_pack_reuse_on = os.getenv('CX_NATIVE_PACK_REUSE') != '0'

// native_pack_fresh_max: the packed blocks a run notes at once (the oldest
// leaves the note for the collector); native_pack_scan_max: the opaque
// list's length up to which a trim looks for a dropped block's other holders
// (past it the dropped blocks are the collector's)
const native_pack_fresh_max = 256
const native_pack_scan_max = 4096

// native_frame_list: an empty list of at most CAP nodes over a caller's frame
// buffer P — pushes up to CAP write there, nothing is allocated; its user
// keeps no reference to it past the frame
@[inline]
fn native_frame_list(p voidptr, cap int) []cx.Node {
	mut a := unsafe { crun_no_nodes }
	unsafe {
		a.data = p
		a.len = 0
		a.cap = cap
		a.flags = .nogrow | .nofree
	}
	return a
}

// native_pk_block: the block a node holds as its octets, nil for any other
@[inline]
fn native_pk_block(n cx.Node) voidptr {
	if n.flags & cx.node_flag_parts != 0 {
		// a part list (https://github.com/cx-home/cx-private/issues/2119 M1) is no pack's
		// block — and asking for its octets would join it
		return unsafe { nil }
	}
	if o := n.bytes_octets() {
		return voidptr(o.str)
	}
	return unsafe { nil }
}

// pk_read: host code read node N — its block, when a pack of this run wrote
// it, is no longer one the run may take again
fn (mut ni NIn) pk_read(n cx.Node) {
	p := native_pk_block(n)
	if isnil(p) || isnil(ni.px) {
		return
	}
	mut x := ni.px
	i := x.f.index(p)
	if i >= 0 {
		x.f.delete(i)
		x.fc.delete(i)
		if native_trace {
			native_tr('cx-native: packed value read at host site ${x.who} (its block kept)')
		}
	}
}

// pk_before_drop notes the packed blocks the opaque list holds from L0 on,
// before a trim to L0
fn (mut ni NIn) pk_before_drop(l0 int) {
	if isnil(ni.px) {
		return
	}
	mut x := ni.px
	x.cand.clear()
	if x.f.len == 0 || l0 < 0 {
		return
	}
	for i in l0 .. ni.opqs.len {
		p := native_pk_block(ni.opqs[i])
		if !isnil(p) && p in x.f && p !in x.cand {
			x.cand << p
		}
	}
}

// pk_after_drop: the trim is done and what it keeps is put again — a noted
// block the list no longer holds anywhere goes to the run's blocks to take
// again; one it still holds stays noted
fn (mut ni NIn) pk_after_drop() {
	if isnil(ni.px) || ni.px.cand.len == 0 {
		return
	}
	mut x := ni.px
	big := ni.opqs.len > native_pack_scan_max
	for p in x.cand {
		i := x.f.index(p)
		if i < 0 {
			continue
		}
		mut held := false
		if !big {
			for o in ni.opqs {
				if native_pk_block(o) == p {
					held = true
					break
				}
			}
		}
		if held {
			continue
		}
		c := x.fc[i]
		x.f.delete(i)
		x.fc.delete(i)
		if !big {
			x.pk.give(p, c)
			if native_trace {
				native_tr('cx-native: pack block given back')
			}
		}
	}
	x.cand.clear()
}

// native_pk_shared: a copy of the run's opaque list for [par] workers — the
// workers read its nodes through their own lists, so no noted block is this
// run's alone any more
fn native_pk_shared(nip &NIn) []cx.Node {
	mut ni := unsafe { &NIn(nip) }
	if !isnil(ni.px) {
		mut x := ni.px
		x.f.clear()
		x.fc.clear()
	}
	return ni.opqs.clone()
}

// gen_host_vals emits the ctx->hcall of host site H over VALS (of shapes
// TYS, already in temporaries): the answer read in H.rt's shape, a miss
// leaving for the compiled tree.
// native_no_errv: none of TYS is an err (errv) — an err passed to a call, an
// operator, a builtin or a literal would meet the walker's error-as-value
// rule, which native code does not apply (cx-private#1963)
// ebv answers V's effective boolean value as a C bool expression: a bool as
// itself, an opaque value through the evaluator's `not` (node_ebv, the
// compiled tree's own reading), negated back; any other shape fails
// (cx-private#1982).
fn (mut g NGen) ebv(v string, t &NTy) string {
	if t.k == .bool_ {
		return v
	}
	if t.k == .opq && !t.errv {
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		r, _ := g.gen_host_vals([tv], [t], NHost{
			bname: 'not'
			tys:   [t]
			rt:    nty(.bool_)
		})
		return '(!(${r}))'
	}
	_, _ := g.fail()
	return ''
}

fn native_no_errv(tys []&NTy) bool {
	for t in tys {
		if !isnil(t) && t.k == .opq && t.errv {
			return false
		}
	}
	return true
}

// native_if_opq_side: a branch answer an [?if] carries opaque beside one of
// another shape (gen_node's if_ arm, cx-core-code#268): an opaque value that
// is no err, may be none and is no number (an opaque number keeps its own
// lanes), or a record, a scalar or a string — a record's fields each such a
// value too. CX_NATIVE_IF_OPQ=0: no such answer is carried, the def refused as
// before — the A/B arm.
const native_if_opq_on = os.getenv('CX_NATIVE_IF_OPQ') != '0'

fn native_if_opq_side(t &NTy) bool {
	if !native_if_opq_on || isnil(t) {
		return false
	}
	return native_if_opq_shape(t, 0)
}

fn native_if_opq_shape(t &NTy, depth int) bool {
	if isnil(t) || depth > 8 || t.errv || t.merr {
		return false
	}
	match t.k {
		.opq {
			return !t.num
		}
		.i64_, .f64_, .bool_, .str {
			return true
		}
		.rec {
			for ft in t.fts {
				if !native_if_opq_shape(ft, depth + 1) {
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

// native_no_errv_held: none of TYS is an err, a value that may be one
// (NTy.merr) aside — a place the walker holds as an item takes it
// (cx-core-code#304)
fn native_no_errv_held(tys []&NTy) bool {
	for t in tys {
		if !isnil(t) && t.k == .opq && t.errv && !t.merr {
			return false
		}
	}
	return true
}

// narrow: V of shape T read where a value that may be an err (NTy.merr) is
// passed on — to a call, an operator, a native def: a 'narrow' host site
// answers it in the opaque shape when it is no err; an err there ends the run
// with it as the answer (the design's errors case (ii), as an 'eff' site
// outside a held place does; cx-core-code#304). Any other shape is as given.
fn (mut g NGen) narrow(v string, t &NTy) (string, &NTy) {
	if isnil(t) || t.k != .opq || !t.merr {
		return v, t
	}
	tv := g.t(t)
	g.b.writeln('  ${tv} = ${v};')
	return g.gen_host_vals([tv], [t], NHost{
		kind: 'narrow'
		tys:  [t]
		rt:   &NTy{
			k:    .opq
			osrc: t.osrc
		}
	})
}

// narrow_all: narrow over each of VALS (temporaries) of shapes TYS
fn (mut g NGen) narrow_all(mut vals []string, mut tys []&NTy) {
	for i, t in tys {
		if !isnil(t) && t.merr {
			vals[i], tys[i] = g.narrow(vals[i], t)
			if !g.ok {
				return
			}
		}
	}
}

fn (mut g NGen) gen_host_vals(vals0 []string, tys0 []&NTy, h0 NHost) (string, &NTy) {
	mut vals := vals0.clone()
	mut tys := tys0.clone()
	// own: the held value's own call (NGen.hnode) — a call, a builtin, an
	// operator or an effect whose answer the walker holds as an item. An err
	// argument there is the item (NHost.perr), the answer taken in the shape
	// that may carry one
	// (cx-core-code#304: [yield [$string $r.name]] over an err row)
	own := g.hold > 0 && !isnil(g.hnode) && g.cur == g.hnode && !isnil(h0.rt)
		&& h0.rt.k in [.i64_, .f64_, .bool_, .str, .opq]
		&& (h0.kind in ['eff', 'bfn', 'cast'] || (h0.kind == '' && (h0.bname != '' || h0.op != '' || h0.name != '')))
	perr := own && tys.any(it.merr)
	if !perr && h0.kind !in ['seq', 'arr', 'emptyyield', 'path', 'narrow', 'id', 'opack', 'opackh', 'strhole']
		&& tys.any(it.merr) {
		// a value that may be an err passed to a call (narrow)
		g.narrow_all(mut vals, mut tys)
		if !g.ok {
			return g.fail()
		}
	}
	mut h := NHost{
		...h0
		tys: tys
	}
	if g.opq_hosts && h.kind == '' && h.bname == '' && h.op == '' && h.name != '' && !h.bpack {
		h = NHost{
			...h
			rt: nty(.opq)
		}
	}
	// a `(…)` / `[…]` literal built by the evaluator and a yield's emptiness
	// test hold an item that may be an err (NTy.merr), as the walker holds it
	// a [?str] hole renders an err's image as the walker renders it (strhole)
	held_kind := perr || h.kind in ['seq', 'arr', 'emptyyield', 'narrow', 'id', 'opack', 'opackh', 'strhole']
	if h.kind != 'path' && !(if held_kind { native_no_errv_held(tys) } else { native_no_errv(tys) }) {
		g.why = 'an err passed on'
		return g.fail()
	}
	// a host site whose answer the walker holds as an item (NGen.hold), or a
	// step of a value that may be an err, answers in the shape that may
	// carry an err: an err it answers is kept as the item and the run goes
	// on (cx-core-code#304). An answer of any other shape keeps the design's
	// errors case (ii)
	if h.rt.k == .opq && !h.rt.errv && (h.kind in ['eff', 'bfn', 'path', 'cast', 'fcomp']
		|| (h.kind == '' && h.bname == '' && h.op == '' && h.name != ''))
		&& (g.hold > 0 || (h.kind == 'path' && tys.any(it.merr))) {
		h = NHost{
			...h
			rt: &NTy{
				k:    .opq
				errv: true
				merr: true
				osrc: h.rt.osrc
			}
		}
	}
	if perr && !h.rt.merr {
		// the held value's own call over an err argument: the err is the item
		// (own, above). An effect's own err answered in a scalar shape keeps
		// errors case (ii): read in the shape that may be an err, a fold over
		// the items ([$sum [?for … [yield [$step $i]]]]) would leave native
		// code (cx-core-code#304's open case)
		h = NHost{
			...h
			rt:   nty_merr()
			perr: perr
		}
	} else if perr {
		h = NHost{
			...h
			perr: true
		}
	}
	// the yield a [$count …] reads (NGen.keepn): its own call's err in a
	// scalar shape is kept beside the items, the run goes on (cx-core-code#305)
	if own && !perr && !isnil(g.keepn) && g.hnode == g.keepn && !h.rt.errv
		&& h.rt.k in [.i64_, .f64_, .bool_, .str]
		&& (h.kind == 'eff' || (h.kind == '' && h.bname == '' && h.op == '' && h.name != '')) {
		h = NHost{
			...h
			keep: true
		}
	} else if !own && !isnil(g.keepn) && g.kst.ok && g.kskip != '' && g.cur in g.kspine
		&& !h.rt.errv {
		// below the held value, on its spine (NGen.kspine, piece 3): the
		// yield's one effect call answering an err in a scalar shape, or —
		// when the yield holds no effect call — a value that may be an err
		// narrowed where it is passed on: the err is the yield, kept beside
		// the items, and the rest of the yield is not run (the walker's
		// call of an err is the err, the call not made)
		if (h.kind == 'eff' && g.kseff && h.rt.k in [.i64_, .f64_, .bool_, .str])
			|| (h.kind == 'narrow' && !g.kseff) {
			h = NHost{
				...h
				keep:  true
				kskip: true
			}
		}
	}
	// a text an earlier host site answered, read only here (NGen.fresh)
	mut drop := []int{}
	for i, v in vals {
		if d := g.fresh[v] {
			if d == g.lpn && tys[i].k == .str {
				drop << i
			}
			g.fresh.delete(v)
		}
	}
	rt := h.rt
	id := g.hosts.len
	g.hosts << NHost{
		...h
		pre:  h.kind != 'eff' && g.neff == 0 && g.lpn == 0 && g.depth == 0
		drop: drop
	}
	g.fid++
	k := g.fid
	r := g.t(rt)
	g.b.writeln('  { uint64_t ha${k}[${if vals.len > 0 { vals.len } else { 1 }}]; uint64_t ho${k} = 0;')
	for i, v in vals {
		g.b.writeln('    ha${k}[${i}] = ${enc(v, tys[i])};')
	}
	if h.keep && g.kst.ok {
		// a keep site (cx-core-code#305): 2 is an err kept on the side err
		// list — the item's index goes beside it ('skeep'), the comprehension's
		// counters take it (piece 2's consumers read them)
		g.nkeep++
		kp := g.kst
		sid := g.hosts.len
		g.hosts << NHost{
			kind: 'skeep'
			tys:  [nty(.i64_)]
			rt:   nty(.i64_)
		}
		g.b.writeln('    { int hr${k} = ctx->hcall(ctx->hctx, ${id}, ha${k}, ${vals.len}, &ho${k}); if (hr${k} == 1) return 1;')
		g.b.writeln('      if (hr${k} == 2) { uint64_t sa${k}[1]; uint64_t so${k} = 0; sa${k}[0] = (uint64_t)(${kp.a}->n); if (ctx->hcall(ctx->hctx, ${sid}, sa${k}, 1, &so${k})) return 1;')
		mut skip := ''
		if h.kskip {
			g.nkskip++
			skip = ' goto ${g.kskip};'
		}
		g.b.writeln('        if (${kp.n}++ == 0) { ${kp.f} = ${kp.a}->n; ${kp.b} = (int64_t)so${k}; }${skip} } }')
	} else {
		g.b.writeln('    if (ctx->hcall(ctx->hctx, ${id}, ha${k}, ${vals.len}, &ho${k})) return 1;')
	}
	g.b.writeln('    ${r} = ${dec('ho${k}', rt)}; }')
	if rt.k == .str {
		g.fresh[r] = g.lpn
	}
	return r, rt
}

// gen_kept_consumer generates item consumer NAME ([$first] / [$last] /
// [$nth] by a literal position / [$str-join] / a held [$sum]) over the
// comprehension KIDS[0] with its yield's own call kept (cx-core-code#305
// piece 2): the items stay in their native shape, an err kept beside them on
// the side err list (NKept). The consumer reads the item the walker reads:
// [$first] item 0, [$last] the last, [$nth] its position, a fold
// ([$str-join], [$sum]) the first err it reaches — when that item is an err,
// the consumer's answer is the err, as the walker's. HELD (the consumer's
// answer the walker holds as an item): the answer travels in the shape that
// may be an err ('sget', or the native answer read back 'id'); otherwise the
// err is the run's answer ('sret', errors case (ii)). A comprehension with
// no keep site generates as before
fn (mut g NGen) gen_kept_consumer(name string, kids []&CN, held bool) (string, &NTy) {
	g.keepw++
	g.keepc = voidptr(kids[0].fr)
	g.kept = NKept{}
	r, rt := g.gen_builtin(name, kids)
	g.keepw--
	g.keepc = unsafe { nil }
	kp := g.kept
	g.kept = NKept{}
	if !g.ok || !kp.ok || isnil(rt) || rt.k in [.never, .opq] {
		return r, rt
	}
	i64t := nty(.i64_)
	pos := g.t(i64t)
	g.b.writeln('  ${pos} = -1;')
	match name {
		'first' {
			g.b.writeln('  if (${kp.n} > 0 && ${kp.f} == 0) ${pos} = ${kp.b};')
		}
		'str-join', 'sum' {
			g.b.writeln('  if (${kp.n} > 0) ${pos} = ${kp.b};')
		}
		else {
			// [$last] / [$nth]: the item's index among the kept errs
			mut ix := '${kp.a}->n - 1'
			if name == 'nth' {
				n1 := scalar_int(kids[1].v) or { return g.fail() }
				ix = '${n1 - 1}'
			}
			ixv := g.t(i64t)
			g.b.writeln('  if (${kp.n} > 0) { ${ixv} = ${ix};')
			fv, _ := g.gen_host_vals([kp.b, kp.n, ixv], [i64t, i64t, i64t], NHost{
				kind: 'sfind'
				tys:  [i64t, i64t, i64t]
				rt:   i64t
			})
			if !g.ok {
				return g.fail()
			}
			g.b.writeln('  ${pos} = ${fv}; }')
		}
	}
	return g.gen_kept_answer(pos, r, rt, held)
}

// yield_may_keep: F's yield is itself an effect call — an impure def's call
// (inlined or not) or a call_e — the only own call a keep site can be
// (gen_host_vals' keep), or holds one effect call on its spine (piece 3);
// any other comprehension is generated as before, so
// a held [$sum] over it still folds its yields as they come (gen_for's sink:
// spectral-norm's rows, native_sum_fold_test)
fn (g &NGen) yield_may_keep(f &CFor) bool {
	y := f.yield
	if isnil(y) || isnil(g.ds) {
		return false
	}
	if g.cn_is_eff(y) {
		return true
	}
	// piece 3 of cx-core-code#305: the yield's one effect call below it, on
	// its spine (keep_spine) — [yield [+ 1 [$str-length [$io:read-file …]]]]
	sp, ne := g.keep_spine(y)
	if ne != 1 {
		return false
	}
	for k, _ in sp {
		if g.cn_is_eff(unsafe { &CN(k) }) {
			return true
		}
	}
	return false
}

// cn_is_eff: N is an effect call — a call_e, or a call_d of an impure def
// (inlined or not) or of an impure native by name
fn (g &NGen) cn_is_eff(n &CN) bool {
	if isnil(n) {
		return false
	}
	if n.k == .call_e {
		return true
	}
	if n.k != .call_d || isnil(g.ds) {
		return false
	}
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) {
		return builtin_is_impure(n.name)
	}
	return clp.declared_impure || clp.has_effects
}

// keep_spine (cx-core-code#305 piece 3): the nodes of yield Y an err passes up
// through to Y — Y, and below an operator (not `and` / `or`), a builtin call
// (not the err tests `is-err` / `kind-of` / `is-kind`), a call of a pure def or
// a path, each of their operands: the walker's call of an err is the err
// (ERR-PROP-1, eval_call checks every argument before any dispatch). An
// effect call, a name read and any other node end the spine (they are on it,
// nothing below them). NE: the effect calls in all of Y, 2 when Y holds a
// node whose parts the count cannot see (a comprehension, a loop, a
// [?fn]) — a keep site below Y skips the rest of Y, so it is taken only
// when what it skips acts nothing
fn (g &NGen) keep_spine(y &CN) (map[voidptr]bool, int) {
	mut sp := map[voidptr]bool{}
	ne := g.cn_effects(y)
	if ne <= 1 {
		g.spine_walk(y, mut sp)
	}
	return sp, ne
}

fn (g &NGen) spine_walk(n &CN, mut sp map[voidptr]bool) {
	if isnil(n) {
		return
	}
	sp[voidptr(n)] = true
	walk := match n.k {
		.op { n.name !in ['and', 'or'] }
		.call_b { n.name !in ['is-err', 'kind-of', 'is-kind'] }
		.call_d { !g.cn_is_eff(n) }
		.path { true }
		else { false }
	}
	if !walk {
		return
	}
	for kid in n.kids {
		g.spine_walk(kid, mut sp)
	}
}

// cn_effects: the effect calls in N (cn_is_eff), 2 past one or when N holds a
// node with parts outside its kids
fn (g &NGen) cn_effects(n &CN) int {
	if isnil(n) {
		return 0
	}
	if !isnil(n.fr) || !isnil(n.c.fbody)
		|| n.k in [.for_, .loop_, .reduce, .iter_, .scan_seq, .map_, .wlit] {
		return 2
	}
	mut c := if g.cn_is_eff(n) { 1 } else { 0 }
	for kid in n.kids {
		c += g.cn_effects(kid)
		if c > 1 {
			return 2
		}
	}
	return c
}

// gen_kept_answer: a kept consumer's answer — R (of shape RT), or the err at
// side err list position POS when POS >= 0 (gen_kept_consumer, gen_reduce;
// cx-core-code#305 piece 2): HELD, in the shape that may be an err; otherwise
// the run's answer (errors case (ii))
fn (mut g NGen) gen_kept_answer(pos string, r string, rt &NTy, held bool) (string, &NTy) {
	i64t := nty(.i64_)
	if held {
		res := g.t(nty_merr())
		g.b.writeln('  if (${pos} >= 0) {')
		ev, _ := g.gen_host_vals([pos], [i64t], NHost{
			kind: 'sget'
			tys:  [i64t]
			rt:   nty_merr()
		})
		if !g.ok {
			return g.fail()
		}
		g.b.writeln('  ${res} = ${ev}; } else {')
		hv := g.t(rt)
		g.b.writeln('  ${hv} = ${r};')
		iv, _ := g.gen_host_vals([hv], [rt], NHost{
			kind: 'id'
			tys:  [rt]
			rt:   nty_merr()
		})
		if !g.ok {
			return g.fail()
		}
		g.b.writeln('  ${res} = ${iv}; }')
		return res, nty_merr()
	}
	g.b.writeln('  if (${pos} >= 0) {')
	_, _ := g.gen_host_vals([pos], [i64t], NHost{
		kind: 'sret'
		tys:  [i64t]
		rt:   i64t
	})
	if !g.ok {
		return g.fail()
	}
	g.b.writeln('  }')
	return r, rt
}

// gen_fresh_drop: the operands VS native code has just copied (a [$concat]
// of texts) — each a text an earlier host site answered and read only here
// (NGen.fresh), outside any loop — are forgotten from the call's given map by
// one 'gdrop' site (native_host_call forgets its arguments, NHost.drop), as a
// host site that reads such a text drops it. The copy holds the bytes now, so
// the node a given text keeps alive is garbage. Inside a loop the round's
// release forgets what the round gave (native_given_release); outside one
// nothing did, and the call held each such text until it returned
// (https://github.com/cx-home/cx-core-code/issues/360: the 'marked' program's
// top-level form is ONE native call, and its three [$str-repeat] answers read
// by [$concat] — 2, 3 and 5 MB — stayed marked to the end: native 39 MB vs the
// walker's 29)
fn (mut g NGen) gen_fresh_drop(vs []string) {
	if g.lpn != 0 {
		return
	}
	mut dv := []string{}
	for v in vs {
		if d := g.fresh[v] {
			g.fresh.delete(v)
			if d == 0 && v !in dv {
				dv << v
			}
		}
	}
	if dv.len == 0 {
		return
	}
	id := g.hosts.len
	g.hosts << NHost{
		kind: 'gdrop'
		tys:  dv.map(nty(.str))
		rt:   nty(.i64_)
		drop: []int{len: dv.len, init: index}
	}
	g.fid++
	k := g.fid
	g.b.writeln('  { uint64_t ha${k}[${dv.len}]; uint64_t ho${k} = 0;')
	for i, v in dv {
		g.b.writeln('    ha${k}[${i}] = ${enc(v, nty(.str))};')
	}
	g.b.writeln('    if (ctx->hcall(ctx->hctx, ${id}, ha${k}, ${dv.len}, &ho${k})) return 1; }')
}

// pass_fresh: temp TV was written from V, read nowhere else — a text an
// earlier host site answered (NGen.fresh) is TV's now
// (https://github.com/cx-home/cx-private/issues/2052)
fn (mut g NGen) pass_fresh(tv string, v string) {
	if d := g.fresh[v] {
		g.fresh.delete(v)
		g.fresh[tv] = d
	}
}

// gen_call_arg is the argument KID of an inlined call, for the callee's
// parameter slot S of body ROOT: a [?map … [par]] whose loop compiled (CN.fr)
// is generated as [?to-array] of the map — its native loop — when the callee
// reads the parameter only as the source of a [?for] / [?for-array] generator
// (cn_slot_only_for_source): such a loop reads the walker's eager iterator
// and an array of the same items alike (cx-private#2046: fannkuch-redux's main
// hands its [par] tallies to combine, which folds them in two [?for]s). Any
// other argument is generated as it is. Kept out of gen_call_d, which
// cli.order places (the OUT floor reads its size).
@[noinline]
fn (mut g NGen) gen_call_arg(kid &CN, root &CN, s int) (string, &NTy) {
	if !isnil(kid) && kid.k == .iter_ && kid.name == 'map_par' && !isnil(kid.fr) && !isnil(root)
		&& cn_slot_only_for_source(root, s) {
		sn := g.snap()
		v, t := g.gen(&CN{
			k:    .to_seq
			name: 'array'
			kids: [kid]
		})
		if g.ok && t.k == .arr {
			return v, t
		}
		g.undo(sn)
	}
	return g.gen(kid)
}

// cn_slot_only_for_source: slot S is read in N, and every read is a [?for]
// generator's whole source (CForStep.expr a .local of S); no lambda written in
// N captures it
fn cn_slot_only_for_source(n &CN, s int) bool {
	mut total := 0
	mut ok := 0
	if !cn_slot_src_walk(n, s, mut total, mut ok) {
		return false
	}
	return total > 0 && total == ok
}

fn cn_slot_src_walk(n &CN, s int, mut total &int, mut ok &int) bool {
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
	for k in n.kids {
		if !cn_slot_src_walk(k, s, mut total, mut ok) {
			return false
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if !isnil(st.expr) && st.expr.k == .local && st.expr.slot == s {
				ok++
			}
			if !cn_slot_src_walk(st.expr, s, mut total, mut ok) || !cn_slot_src_walk(st.skip, s, mut total, mut ok)
				|| !cn_slot_src_walk(st.chunk, s, mut total, mut ok) {
				return false
			}
			if !isnil(st.bar) {
				if !cn_slot_src_walk(st.bar.gkey, s, mut total, mut ok) {
					return false
				}
				for k in st.bar.keys {
					if !cn_slot_src_walk(k, s, mut total, mut ok) {
						return false
					}
				}
			}
		}
		if !cn_slot_src_walk(n.fr.yield, s, mut total, mut ok) {
			return false
		}
	}
	return true
}

// gen_spliced is a `(…)` / `[…]` literal with a [?splice E] item
// (cx-private#2046 item G: binary-trees' main, mandelbrot's rows,
// k-nucleotide's main-lines). The compiled tree's exec_seq / exec_arr: the
// items in order, a [?splice] item's value adopting its members
// (splice_value_into). When every plain item and every spliced sequence's
// element share one native scalar, string or record shape, the literal is a
// native sequence: the plain items' values and the spliced sequences'
// elements copied in order (an empty one adds none). Any other mix — a
// spliced value that is no native sequence (an opaque, a tree), a spliced
// sequence of sequences, items of several shapes — is built by ctx->hcall
// from the items' values with the walker's own splice_value_into, opaque here.
fn (mut g NGen) gen_spliced(n &CN) (string, &NTy) {
	// bcat: this literal is the one argument of a bytes:concat call (gen_host_call's caller)
	bcat := !isnil(g.bcat) && g.bcat == voidptr(n)
	g.bcat = unsafe { nil }
	if n.c.kinds.len != n.kids.len || (n.k == .seq && n.c.asts.len != n.kids.len) {
		g.why = '${n.k} with a [?splice] item: the items'
		return g.fail()
	}
	mut tvs := []string{}
	mut tys := []&NTy{}
	mut et := nty(.never)
	mut native := true
	for i, kid in n.kids {
		v, t := g.gen(kid)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		tvs << tv
		tys << t
		// the shape this item adds to the literal: a spliced sequence's
		// element, a plain item's own
		mut ity := t
		if n.c.kinds[i] == 'splice' {
			if t.k != .arr || isnil(t.elem) || t.elem.k == .never {
				native = false
				continue
			}
			ity = t.elem
		}
		if !(ity.scalar() || ity.k == .str || ity.k == .rec) {
			native = false
		}
		if et.k != .never && !ty_eq(et, ity) {
			native = false
		}
		et = ity
	}
	if native && et.k != .never {
		at := &NTy{
			k:     .arr
			elem:  et
			array: n.k == .arr
			mark:  if n.k == .arr { arr_marker_name } else { seq_marker_name }
		}
		ln := g.t(nty(.i64_))
		mut sum := []string{}
		mut plain := 0
		for i, tv in tvs {
			if n.c.kinds[i] == 'splice' {
				sum << '${tv}->n'
			} else {
				plain++
			}
		}
		sum << '${plain}'
		total := sum.join(' + ')
		g.b.writeln('  ${ln} = ${total};')
		r := g.t(at)
		g.b.writeln('  ${r} = cxn_arr(ctx, ${ln}); if (!${r}) return 1;')
		g.b.writeln('  ${r}->n = 0;')
		for i, tv in tvs {
			if n.c.kinds[i] == 'splice' {
				g.b.writeln('  { int64_t k_; for (k_ = 0; k_ < ${tv}->n; k_++) ${r}->d[${r}->n++] = ${tv}->d[k_]; }')
			} else {
				g.b.writeln('  ${r}->d[${r}->n++] = ${enc(tv, tys[i])};')
			}
		}
		return r, at
	}
	if bcat && n.k == .seq && tvs.len == 1 && n.c.kinds[0] == 'splice' && native_ty_opq_rows(tys[0]) {
		// P7 list cut (b), https://github.com/cx-home/cx-private/issues/2119: the literal of
		// a bytes:concat call that is one spliced native collection of opaque rows (a [par]
		// map's) makes no 'seq' site — the concat's own site takes it and reads the rows itself
		// (native_host_bcat): rows that are a sink's slots in order answer the image with
		// no list made of them (0.38 MB of values at 16,000 rows)
		if native_trace {
			native_tr('cx-native: bytes:concat of one spliced collection of opaque rows: its site reads the rows')
		}
		g.bcat_hit = true
		return tvs[0], tys[0]
	}
	return g.gen_host_vals(tvs, tys, NHost{
		kind:   if n.k == .seq { 'seq' } else { 'arr' }
		tys:    tys
		rt:     nty(.opq)
		kast:   n.c.asts
		skinds: n.c.kinds
	})
}

// gen_self_call is a call of the def being generated with its own argument
// shapes: the arguments (and the free names' values the function was given)
// in a fresh argument array, a C call of cxn_main, its answer typed by the
// def's noted answer; a bail of the callee bails the caller.
fn (mut g NGen) gen_self_call(n &CN) (string, &NTy) {
	if isnil(g.self_rt) {
		if g.why == '' {
			g.why = 'self call ${n.name}: no noted answer'
		}
		return g.fail()
	}
	mut encs := []string{}
	for i, kid in n.kids {
		v, t := g.gen_self_arg(kid)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		if !ty_eq(t, g.rsig[i]) {
			if g.why == '' {
				g.why = 'self call ${n.name}: argument ${i} ${t.key()} is not ${g.rsig[i].key()}'
			}
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		encs << enc(tv, t)
	}
	g.selfs++
	r := g.t(g.self_rt)
	g.b.writeln('  { uint64_t ra_[32]; uint64_t ro_ = 0; int rc_;')
	for i, e in encs {
		g.b.writeln('    ra_[${i}] = ${e};')
	}
	g.b.writeln('    for (int j_ = 0; j_ < ${g.nfree}; j_++) ra_[${g.narg} + j_] = a[${g.narg} + j_];')
	g.b.writeln('    if (cxn_depth >= 256) return 1;')
	// cx-core-code#145: an answer that holds no pointer outlives nothing the
	// callee built, so the arena goes back to the mark taken before the call
	flat := native_flat_answer(g.self_rt)
	if flat > 0 && native_rec_value_on && !native_trace {
		g.rec_value_call(n, flat, r)
		return r, g.self_rt
	}
	if flat >= 0 {
		g.b.writeln('    int64_t mk_[5]; ctx->mark(ctx->arena, mk_); mk_[4] = -1;')
	}
	g.b.writeln('    cxn_depth++; rc_ = ${g.fname}(ra_, &ro_, ctx); cxn_depth--;')
	g.b.writeln('    if (rc_) return 1;')
	if flat == 0 {
		g.b.writeln('    ctx->release(ctx->arena, mk_);')
	} else if flat > 0 {
		g.b.writeln('    { uint64_t rv_[${flat}]; memcpy(rv_, (const void*)(uintptr_t)ro_, ${8 * flat}); ctx->release(ctx->arena, mk_);')
		g.b.writeln('      uint64_t* rp_ = (uint64_t*)cxn_alloc(ctx, ${8 * flat}); if (!rp_) return 1; memcpy(rp_, rv_, ${8 * flat}); ro_ = (uint64_t)(uintptr_t)rp_; }')
	}
	g.b.writeln('    ${r} = ${dec('ro_', g.self_rt)}; }')
	return r, g.self_rt
}

// rec_value_call ends a self call whose answer is a record of FLAT plain
// numbers (native_rec_value_on (a), https://github.com/cx-home/cx-private/issues/2120
// S3): the callee's garbage goes back in the open — the bump's cur / left
// (and the arena's count of given nodes) saved in locals before the call, set
// back after it when the bump is still in the same chunk (the distance it moved
// is what left went down by, the test loop_compact writes) and nothing was
// given meanwhile; else the garbage stays for the enclosing round's release
// (ctx->release would have handed back the chunks — rare, and safe to keep).
// The record's words go to the caller's stack words (rs<k>) when its [?let]
// name is read by member only (NGen.rvstack), else to an inline bump. No
// ctx->mark / ctx->release call, no copy through a second temporary
fn (mut g NGen) rec_value_call(n &CN, flat int, r string) {
	g.fid++
	k := g.fid
	st := g.b.len
	g.b.writeln('    /* cxn rec by value */')
	g.b.writeln('    cxn_bump* sb${k} = (cxn_bump*)ctx->arena; uint8_t* sc${k} = sb${k}->cur; int64_t sl${k} = sb${k}->left; int64_t sg${k} = sb${k}->gives;')
	g.b.writeln('    cxn_depth++; rc_ = ${g.fname}(ra_, &ro_, ctx); cxn_depth--;')
	g.b.writeln('    if (rc_) return 1;')
	if !isnil(g.rvstack) && g.rvstack == voidptr(n) {
		g.tdecl << '  uint64_t rs${k}[${flat}];'
		for i in 0 .. flat {
			g.b.writeln('    rs${k}[${i}] = ((const uint64_t*)(uintptr_t)ro_)[${i}];')
		}
		g.b.writeln('    if ((int64_t)((uintptr_t)sb${k}->cur - (uintptr_t)sc${k}) == sl${k} - sb${k}->left && sb${k}->gives == sg${k}) { sb${k}->cur = sc${k}; sb${k}->left = sl${k}; }')
		g.b.writeln('    ro_ = (uint64_t)(uintptr_t)rs${k};')
		g.rbv << st
		g.rbv << g.b.len
	} else {
		g.b.writeln('    if ((int64_t)((uintptr_t)sb${k}->cur - (uintptr_t)sc${k}) == sl${k} - sb${k}->left && sb${k}->gives == sg${k}) {')
		mut ws := []string{}
		for i in 0 .. flat {
			ws << 'w${i}_ = ((const uint64_t*)(uintptr_t)ro_)[${i}]'
		}
		g.b.writeln('      uint64_t ${ws.join(', ')}; sb${k}->cur = sc${k}; sb${k}->left = sl${k};')
		g.b.writeln('      uint64_t* rp_ = (uint64_t*)cxn_alloc(ctx, ${8 * flat}); if (!rp_) return 1;')
		for i in 0 .. flat {
			g.b.writeln('      rp_[${i}] = w${i}_;')
		}
		g.b.writeln('      ro_ = (uint64_t)(uintptr_t)rp_; }')
	}
	if native_leaf_open_on {
		// S9: the call's garbage goes back here, not at its loop's carry
		g.lip_skip << st
		g.lip_skip << g.b.len
	}
	g.b.writeln('    ${r} = ${dec('ro_', g.self_rt)}; }')
}

// cn_member_only_rv: cn_member_only, a [continue] / [break] and a `(…)`
// literal allowed too — the values they hand on are the members read, never
// the record (fannkuch-redux's node loop: [continue … [+ $sum $t.checksum]
// [$max ($most, $t.most)]])
fn cn_member_only_rv(n &CN, slot int) bool {
	if isnil(n) {
		return true
	}
	match n.k {
		.local {
			return n.slot != slot
		}
		.path {
			if n.kids.len == 1 && n.kids[0].k == .local && n.kids[0].slot == slot {
				return n.steps.len >= 1 && n.steps.all(it.kind == .member && it.name_kind == '')
			}
		}
		.lit, .free, .map_, .op, .if_, .logic, .let_, .call_b, .call_d, .cast, .cont, .brk, .seq {}
		else {
			return false
		}
	}
	if !isnil(n.fr) {
		return false
	}
	for kid in n.kids {
		if !cn_member_only_rv(kid, slot) {
			return false
		}
	}
	return true
}

// native_flat_answer: 0 when an answer of shape t is a scalar, the field
// count when it is a record or tuple of scalars (copied out across the
// release), -1 when it holds a pointer (the arena is kept)
fn native_flat_answer(t &NTy) int {
	if t.k in [.i64_, .f64_, .bool_] {
		return 0
	}
	if t.k in [.rec, .tup] && t.fts.len > 0 && t.fts.len <= 32 {
		for ft in t.fts {
			if ft.k !in [.i64_, .f64_, .bool_] {
				return -1
			}
		}
		return t.fts.len
	}
	return -1
}

// gen_reduce is the compiled [?reduce]: the init, then the step over each
// item with the accumulator and the item in the step's two slots.
fn (mut g NGen) gen_reduce(n &CN) (string, &NTy) {
	sk := n.kids[0]
	if (sk.k == .call_b && sk.name == 'range' && sk.kids.len in [2, 3]) || sk.k == .call_d {
		// over an int [$range LO HI] / [$range LO HI STEP], or a call of a
		// pure def whose body is one (fasta's [$line-starts $n] =
		// [$range 0 [- $n 1] 60]), walked in place: never the range's array
		// (fasta 25,000,000 held 10 n / 60 ints of them, ~33 MB of its 41.6 MB
		// peak against Go's 4.7: https://github.com/cx-home/cx-private/issues/2052
		// clause 1). The step's err ends a fold on the walker, and no native
		// value is an err; a source of another shape is generated below
		sp := g.snap()
		nf, nc := g.neff, g.ncatch
		rb := g.range_bounds(sk)
		if rb.ok {
			iv, it := g.gen(n.kids[1])
			if !g.ok || it.k == .never || !native_no_errv([it]) {
				return g.fail()
			}
			acc := g.t(it)
			g.b.writeln('  ${acc} = ${iv};')
			ii := g.t(nty(.i64_))
			if rb.st == '' {
				// the loop variable must not overflow past INT64_MAX
				if !g.reduce_fold(n, acc, it, ii, nty(.i64_), '  for (${ii} = ${rb.lo}; ${ii} <= ${rb.hi}; ${ii}++) {',
					'  if (${ii} == 9223372036854775807LL) return 1;', ii) {
					return g.fail()
				}
				return acc, it
			}
			// the walker's inclusive strided walk (gen_for's stepped clause):
			// down for a negative step, nothing when the direction disagrees;
			// a zero step leaves for the walker (its CXER0100), as does a step
			// that would carry the loop variable past int64's ends
			sv := rb.st
			g.b.writeln('  if (${sv} == 0) return 1;')
			if !g.reduce_fold(n, acc, it, ii, nty(.i64_), '  for (${ii} = ${rb.lo}; ${sv} > 0 ? ${ii} <= ${rb.hi} : ${ii} >= ${rb.hi}; ${ii} += ${sv}) {',
				'  if (${sv} > 0 ? ${ii} > 9223372036854775807LL - ${sv} : ${ii} < (-9223372036854775807LL - 1) - ${sv}) return 1;', ii) {
				return g.fail()
			}
			return acc, it
		}
		if sk.k == .call_b && sk.kids.len == 2 {
			// a two-argument int range the fold cannot walk fails the function as
			// it did before range_bounds, so the caller's typed retry runs; the
			// generic arm below would host the fold as a compiled-tree node, and
			// an effect in its step is then refused (cx-private#2055)
			return g.fail()
		}
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
	}
	if g.map_values_src(sk) {
		// over [$map:values R], R a native record: a step per field
		// (gen_reduce_rec_values); a source of another shape is generated
		// below as before
		sp := g.snap()
		nf, nc := g.neff, g.ncatch
		rv, rt := g.gen_reduce_rec_values(n)
		if g.ok {
			return rv, rt
		}
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
	}
	snap_b := g.b.len
	// a comprehension source whose yield's own call may keep an err beside
	// the items (cx-core-code#305 piece 2b): the walker's reduce answers the
	// first err item whatever the lambda does
	held := g.hold > 0 && !isnil(g.hnode) && g.cur == g.hnode
	kfor := n.kids[0].k == .for_ && !isnil(n.kids[0].fr) && g.yield_may_keep(n.kids[0].fr)
	if kfor {
		g.keepf = voidptr(n.kids[0].fr)
		g.kept = NKept{}
	}
	mut src, mut ts := g.gen(n.kids[0])
	g.keepf = unsafe { nil }
	kp := if kfor { g.kept } else { NKept{} }
	g.kept = NKept{}
	if g.ok && !kfor && ts.k == .tup && g.map_values_src(sk) {
		// a record's values read in their noted shape (a tuple of mixed
		// cells): read opaque ('id' site), folded through 'oseq' below
		tv := g.t(ts)
		g.b.writeln('  ${tv} = ${src};')
		src, ts = g.gen_host_vals([tv], [ts], NHost{
			kind: 'id'
			tys:  [ts]
			rt:   nty(.opq)
		})
	}
	if g.ok && !kfor && ts.k == .opq && (!ts.errv || ts.merr) && (ts.olst || g.map_values_src(sk)) {
		// a list the interpreter made (NTy.olst: an .fcomp node's
		// [?to-array] answer) or an opaque record's values: folded over its
		// items, each opaque, through the 'oseq' site — the cx pivots
		// queries' cb-ck checksum over their answer's rows and each row's
		// values (cx-private#2047), which ran as a compiled-tree node beside
		// the query's effects and refused the whole form (cx-private#2055).
		// The site leaves the run only for a value that is not a list (an
		// err map:values answered: an error-class leave)
		ov := g.t(ts)
		g.b.writeln('  ${ov} = ${src};')
		src, ts = g.gen_host_vals([ov], [ts], NHost{
			kind: 'oseq'
			tys:  [ts]
			rt:   &NTy{
				k:     .arr
				elem:  nty(.opq)
				array: false
			}
		})
		if g.ok && native_trace {
			native_tr('cx-native: reduce over an opaque list, its items through oseq')
		}
	}
	if g.ok && ((ts.k == .opq && !ts.errv) || ts.k == .tree || ts.k == .tup) {
		// a source the loop below does not walk — opaque (a mixed-kind
		// array, a collection past the native sizes), a tree (the empty
		// array's shape) or a tuple (cx-private#2001) — the fold run
		// by the compiled tree where it sits (gen_cn_host, cx-private#2000)
		g.b.go_back_to(snap_b)
		return g.gen_cn_host(n)
	}
	if !g.ok || ts.k != .arr {
		return g.fail()
	}
	sv := g.t(ts)
	g.b.writeln('  ${sv} = ${src};')
	iv, it := g.gen(n.kids[1])
	if !g.ok || it.k == .never || !native_no_errv([it]) {
		return g.fail()
	}
	acc := g.t(it)
	g.b.writeln('  ${acc} = ${iv};')
	ii := g.t(nty(.i64_))
	if !g.reduce_fold(n, acc, it, dec('${sv}->d[${ii}]', ts.elem), ts.elem, '  for (${ii} = 0; ${ii} < ${sv}->n; ${ii}++) {',
		'', ii) {
		return g.fail()
	}
	if kp.ok && it.k in [.i64_, .f64_, .bool_, .str] {
		pos := g.t(nty(.i64_))
		g.b.writeln('  ${pos} = -1; if (${kp.n} > 0) ${pos} = ${kp.b};')
		return g.gen_kept_answer(pos, acc, it, held)
	}
	return acc, it
}

// NRangeB: the int bounds of a range a fold walks in place — LO, HI and
// STEP as C names of this unit, STEP '' for the two-argument range's 1
struct NRangeB {
	ok bool
	lo string
	hi string
	st string
}

// range_bounds generates the bounds of SK when it is an int range a fold can
// walk in place: [$range LO HI] / [$range LO HI STEP], no name of it
// shadowed, or a call of a pure def (no capture, no noted answer, not on the
// inline chain) whose compiled body is such a range — its arguments in the
// def's parameter slots, as gen_call_d inlines it, and the range's
// arguments read there. Not ok for any other SK (nothing to undo but what
// the caller's snapshot holds).
fn (mut g NGen) range_bounds(sk &CN) NRangeB {
	if isnil(sk) || !g.ok {
		return NRangeB{}
	}
	if sk.k == .call_b && sk.name == 'range' && sk.kids.len in [2, 3] && !n_shadowed(g.ds, 'range') {
		g.host_name('range')
		if !g.ok {
			return NRangeB{}
		}
		mut vs := []string{}
		for k in sk.kids {
			v, t := g.gen(k)
			if !g.ok || t.k != .i64_ {
				g.nok()
				return NRangeB{}
			}
			tv := g.t(nty(.i64_))
			g.b.writeln('  ${tv} = ${v};')
			vs << tv
		}
		return NRangeB{
			ok: true
			lo: vs[0]
			hi: vs[1]
			st: if vs.len == 3 { vs[2] } else { '' }
		}
	}
	if sk.k != .call_d || sk.c.keys.len > 0 || sk.cxf || isnil(g.ds)
		|| sk.name in g.ds.bindings || g.depth >= 6
		|| (!isnil(g.cap) && sk.name in *g.cap) {
		return NRangeB{}
	}
	clp := scope_closure_ptr(g.ds, sk.name)
	if isnil(clp) {
		return NRangeB{}
	}
	cl := *clp
	if cl.declared_impure || cl.has_effects || cl.is_idempotent || cl.is_memo || cl.returns_type != ''
		|| isnil(cl.compiled()) || isnil(cl.compiled().root) || cl.captured_len() > 0
		|| cl.compiled().nparam != sk.kids.len || cl.params.len != sk.kids.len
		|| cl.partial_target().len > 0 || cl.operator_head() != '' || cl.builtin_name != ''
		|| voidptr(cl.compiled()) == g.root || voidptr(cl.compiled()) in g.inl {
		return NRangeB{}
	}
	root := cl.compiled().root
	if root.k != .call_b || root.name != 'range' || root.kids.len !in [2, 3]
		|| n_shadowed(cl.defining_scope, 'range') {
		return NRangeB{}
	}
	g.host_name(sk.name)
	if !g.ok {
		return NRangeB{}
	}
	mut vals := []string{}
	mut tys := []&NTy{}
	for i, kid in sk.kids {
		if (kid.k == .iter_ && kid.name == 'fn_val') || (kid.k == .local && (kid.slot + g.soff) in g.lams) {
			return NRangeB{}
		}
		v, t := g.gen_call_arg(kid, root, i)
		if !g.ok || t.k == .never {
			g.nok()
			return NRangeB{}
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		vals << tv
		tys << t
	}
	g.narrow_all(mut vals, mut tys)
	if !g.ok || !native_no_errv(tys) {
		g.nok()
		return NRangeB{}
	}
	saved_off := g.soff
	saved_ds := g.ds
	saved_loops := g.loops.clone()
	saved_lcap := g.lcap.clone()
	base := g.nslots
	g.soff = base
	g.nslots = base + cl.compiled().nslots
	g.ds = cl.defining_scope
	g.depth++
	g.inl << voidptr(cl.compiled())
	g.odef = true
	g.loops = []NLoop{}
	g.lcap = map[string]int{}
	for i, v in vals {
		g.write_slot(i, tys[i], v)
	}
	rb := g.range_bounds(root)
	g.lcap = saved_lcap.clone()
	if !g.ok {
		// refused inside the inlined callee: no cache mark (nok)
		g.finl = true
	}
	g.inl.delete_last()
	g.depth--
	g.soff = saved_off
	g.ds = saved_ds
	g.loops = saved_loops
	return rb
}

// map_values_src: node N is [$map-values R] — the builtin by its own name,
// or a pure def that forwards its one parameter to it (cx-stdlib/map's
// values, under any alias: the cx pivots queries' cbmap:values) — no name of
// the chain shadowed. The walker answers the map's values in entry order.
fn (g &NGen) map_values_src(n &CN) bool {
	if isnil(n) || n.kids.len != 1 || n.c.keys.len > 0 || isnil(g.ds) {
		return false
	}
	if n.name == 'map-values' && n.k in [.call_b, .call_d] {
		return isnil(scope_closure_ptr(g.ds, n.name)) && !n_shadowed(g.ds, n.name)
	}
	if n.k != .call_d || n.name in g.ds.bindings || (!isnil(g.cap) && n.name in *g.cap) {
		return false
	}
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) || clp.declared_impure || clp.has_effects || clp.captured_len() > 0
		|| clp.partial_target().len > 0 || clp.operator_head() != '' {
		return false
	}
	if clp.builtin_name != '' {
		return clp.builtin_name == 'map-values'
	}
	if tgt := native_forward_target(clp) {
		return tgt == 'map-values' && !n_shadowed(clp.defining_scope, tgt)
	}
	return false
}

// gen_reduce_rec_values is [?reduce [$map:values R] …] over a native record R
// (cx-private#2047: the cx pivots queries' checksum cb-ck folds each answer
// row's cells, [?reduce [$cbmap:values $r] …], over records of text, float
// and int fields — a compiled-tree node while [$map:values R] was a call
// through the evaluator with an opaque answer): the init, then one step per
// field in the record's key order (the map's entry order, the walker's
// values), the item in the field's own shape, the accumulator's shape the
// same after every step (reduce_fold). None (g.ok false) for any other R.
fn (mut g NGen) gen_reduce_rec_values(n &CN) (string, &NTy) {
	rv, rt := g.gen(n.kids[0].kids[0])
	if !g.ok || rt.k != .rec || rt.errv {
		return g.fail()
	}
	rvv := g.t(rt)
	g.b.writeln('  ${rvv} = ${rv};')
	iv, it := g.gen(n.kids[1])
	if !g.ok || it.k == .never || !native_no_errv([it]) {
		return g.fail()
	}
	acc := g.t(it)
	g.b.writeln('  ${acc} = ${iv};')
	for i, ft in rt.fts {
		if ft.k == .never || ft.errv {
			return g.fail()
		}
		if !g.reduce_fold(n, acc, it, dec('(${rvv})[${i}]', ft), ft, '  {', '', '') {
			return g.fail()
		}
	}
	if native_trace {
		native_tr('cx-native: reduce over a record\'s values, a step per field')
	}
	return acc, it
}

// reduce_fold generates a fold's loop: HEAD opens the C loop, the
// accumulator ACC (shape IT) and the item ITEM (shape TI) take the step's
// two slots, the step runs, ACC takes its answer, TAIL runs, the loop
// closes. The accumulator is the fold's own when reduce_owned proves the
// step (cx-private#1934 lever 4): the init's items are copied once before
// the loop and the step's put over the accumulator writes in place
// (gen_arr_put's fresh array), so n-body's pull writes the pair's two
// bodies into the fold's array instead of copying the five bodies at
// every pair. The loop is generated plain again when the reads of the
// accumulator generated do not all carry the proof's acceptance (one
// reached a call made through the evaluator, whose answer may keep it).
// False when the step leaves the subset.
fn (mut g NGen) reduce_fold(n &CN, acc string, it &NTy, item string, ti &NTy, head string, tail string, idx string) bool {
	own := it.k == .arr && it.array && g.reduce_owned(n)
	// records in place (NRip): the items are records of scalars and the
	// proof found a put to write in place
	mut rip := own && voidptr(n) in g.rip_folds && it.elem.k == .rec && it.elem.fts.len > 0
	if rip {
		for ft in it.elem.fts {
			if !ft.scalar() {
				rip = false
			}
		}
	}
	if it.k == .rec && g.gen_fold_srec(n, acc, it, item, ti, head, tail, idx) {
		// the record accumulator in C variables, its string field appended
		// in a buffer (https://github.com/cx-home/cx-private/issues/2052)
		return true
	}
	snap_b := g.b.len
	snap_st := g.st.clone()
	snap_hosts := g.hosts.len
	snap_kops := g.kops
	snap_frees := g.frees.len
	snap_ftys := g.ftys.len
	snap_fslot := g.fslot.clone()
	snap_selfs := g.selfs
	snap_reads := g.own_reads
	snap_ok := g.own_ok
	// the init is a [?loop] name's own state (or an inlined def's parameter
	// bound to it): copied while its flag is 0 — before the loop's first
	// round — only (cx-private#2051, the loop arm)
	mut lo := ''
	if n.kids[1].k == .local {
		lo = g.loop_owned[n.kids[1].slot + g.soff] or { '' }
	}
	pre := if lo != '' { '  if (!${lo}) ' } else { '  ' }
	for attempt in 0 .. 2 {
		owned := own && attempt == 0
		no := g.owned.len
		if owned && rip {
			// every record of the init copied too: the step's puts write
			// the fold's own records
			nb := 8 * it.elem.fts.len
			g.b.writeln('${pre}{ cxa* ci_ = ${acc}; ${acc} = cxn_arr(ctx, ci_->n); if (!${acc}) return 1; for (int64_t k_ = 0; k_ < ci_->n; k_++) { uint64_t* rs_ = (uint64_t*)(uintptr_t)(ci_->d[k_]); uint64_t* rd_ = (uint64_t*)cxn_alloc(ctx, ${nb}); if (!rd_) return 1; memcpy(rd_, rs_, ${nb}); ${acc}->d[k_] = ((uint64_t)(uintptr_t)(rd_)); } ${acc}->n = ci_->n; }')
			g.owned << n.slots[0] + g.soff
			g.rip_on[voidptr(n)] = true
		} else if owned {
			g.b.writeln('${pre}{ cxa* ci_ = ${acc}; ${acc} = cxn_arr(ctx, ci_->n); if (!${acc}) return 1; if (ci_->n <= 16) { int64_t k_; for (k_ = 0; k_ < ci_->n; k_++) ${acc}->d[k_] = ci_->d[k_]; } else memcpy(${acc}->d, ci_->d, 8 * ci_->n); ${acc}->n = ci_->n; }')
			g.owned << n.slots[0] + g.soff
		}
		// a plain fold's steps hand the next only the accumulator: past a mark
		// taken before the first, each step's garbage goes back once it has
		// taken native_compact_bytes or crossed a chunk, the accumulator copied
		// past the release as a loop name is (loop_compact). fasta's write kept
		// all 416,671 lines' garbage: 3.12 GB against the walker's 19.4 MB
		// (cx-private#2047)
		mut fmk := ''
		// fob: the opaque list's length at the fold's entry, when the
		// accumulator carries opaque values the step makes anew each round
		// (fasta's write: io:write-string's answer) — each round packs the
		// list back to it with the accumulator's opaque values put again
		// (opq_pack), as a [?loop]'s [continue] does; the release's own
		// trim stays off (m[4] = -1). Before the pack every round's host
		// answers stayed to the def's end: fasta 25,000,000's 4.17 million
		// lines kept three nodes each, 749 MB against Go's 4.6
		// (cx-private#2052)
		mut fob := ''
		if !owned && native_ty_compact(it) {
			g.fid++
			fmk = 'fm${g.fid}'
			g.tdecl << '  int64_t ${fmk}[5];'
			g.b.writeln('  ctx->mark(ctx->arena, ${fmk});')
			if ty_has_opq(it) {
				g.b.writeln('  ${fmk}[4] = -1;')
				if native_opq_packable(it) {
					fob, _ = g.gen_host_vals([], [], NHost{
						kind: 'olen'
						rt:   nty(.i64_)
					})
					if !g.ok {
						return false
					}
				}
			}
		}
		saved := g.st.clone()
		g.b.writeln(head)
		g.b.writeln(sig_poll(idx))
		g.write_slot(n.slots[0], it, acc)
		g.write_slot(n.slots[1], ti, item)
		saved_loops := g.loops.clone()
		g.loops = []NLoop{}
		hosts_before_step := g.hosts.len
		// the step's answer is the next accumulator, no held item (NGen.fstep)
		shold, shnode := g.hold, g.hnode
		g.hold, g.hnode = 0, unsafe { nil }
		g.fstep++
		bv, bt := g.gen(n.kids[2])
		g.fstep--
		g.hold, g.hnode = shold, shnode
		g.loops = saved_loops
		g.owned.trim(no)
		g.rip_on.delete(voidptr(n))
		if !g.ok || !ty_eq(bt, it) {
			return false
		}
		if owned && g.own_reads - snap_reads != g.own_ok - snap_ok {
			if native_trace {
				native_tr('cx-native: reduce owned dropped (${g.own_reads - snap_reads} reads, ${g.own_ok - snap_ok} accepted)')
			}
			g.b.go_back_to(snap_b)
			g.st = snap_st.clone()
			g.hosts.trim(snap_hosts)
			g.kops = snap_kops
			g.frees.trim(snap_frees)
			g.ftys.trim(snap_ftys)
			g.fslot = snap_fslot.clone()
			g.selfs = snap_selfs
			g.own_reads = snap_reads
			g.own_ok = snap_ok
			continue
		}
		g.b.writeln('  ${acc} = ${bv};')
		if fob != '' && g.hosts.len > hosts_before_step {
			// the step made host calls: the round's opaque answers go, the
			// accumulator's are put again at the entry length
			g.opq_pack(fob, native_opq_slots(acc, it))
			if !g.ok {
				return false
			}
		}
		if fmk != '' {
			g.loop_compact(NLoop{
				mk:    fmk
				types: [it]
				force: g.hosts.len > hosts_before_step && ty_has_str(it)
			}, [acc])
		}
		if tail != '' {
			g.b.writeln(tail)
		}
		g.b.writeln('  }')
		g.st = saved.clone()
		if owned && rip {
			g.rip_done = voidptr(n)
		}
		if owned && native_trace {
			native_tr('cx-native: reduce owned')
			if rip {
				native_tr('cx-native: reduce records in place')
			}
		}
		return true
	}
	return false
}

// gen_fold_srec generates the fold N (reduce_fold's arguments) with its record
// accumulator kept in C variables, one per field
// (https://github.com/cx-home/cx-private/issues/2052: fasta's line, the fold
// `{seed: …, text: [$concat $line.text LETTER]}` over 1..60, allocated a
// record and a fresh copy of the text for every letter — 200,000,000 records
// and copies for fasta 25,000,000, a release every few lines to give them
// back). The fold qualifies when the accumulator is a record of scalars and
// strings and the step's answer, through [?let] tails, is a record literal of
// the same keys: the step reads the accumulator by member only (the field's
// variable; a whole read fails this generation and the fold is generated
// plain, reduce_fold's own loop), the literal assigns the fields
// (gen_srec_tail), and the record is allocated once, after the loop. A
// string field the literal builds as [$concat ACC.F X…] is appended in a
// buffer the fold owns (capacity doubled when it is full, so a fold that
// grows a text by N appends copies O(N) bytes, not O(N²)): each step's text
// is a header over the buffer's first bytes, which no later append writes —
// an earlier step's text stays what it was. The header is the fold's own
// (one C struct) when the step reads the field nowhere else. False, with
// nothing generated, when the fold does not qualify or the step leaves the
// subset this way.
fn (mut g NGen) gen_fold_srec(n &CN, acc string, it &NTy, item string, ti &NTy, head string, tail string, idx string) bool {
	if native_srec_off || n.kids.len != 3 || n.slots.len < 2 || it.fts.len == 0 || it.fts.len > 8
		|| it.keys.len != it.fts.len || it.errv || it.merr {
		return false
	}
	for ft in it.fts {
		if ft.k !in [.i64_, .f64_, .bool_, .str] || ft.errv || ft.merr {
			return false
		}
	}
	mut tn := n.kids[2]
	for tn.k == .let_ && tn.kids.len > 0 {
		tn = tn.kids[tn.kids.len - 1]
	}
	if tn.k != .map_ || tn.kids.len != it.fts.len || tn.c.keys != it.keys {
		return false
	}
	abs := n.slots[0] + g.soff
	if abs in g.srecs {
		return false
	}
	sp := g.snap()
	nf, nc := g.neff, g.ncatch
	saved_loops := g.loops.clone()
	shold, shnode := g.hold, g.hnode
	sfstep := g.fstep
	g.fid++
	k := g.fid
	mut sr := &NSRec{
		ty:    it
		tail:  voidptr(tn)
		reads: []int{len: it.fts.len}
		bp:    'sbp${k}'
		bc:    'sbc${k}'
		bf:    'sbf${k}'
		bh:    'sbh${k}'
	}
	for i, ft in it.fts {
		v := g.t(ft)
		g.b.writeln('  ${v} = ${dec('(${acc})[${i}]', ft)};')
		sr.vars << v
	}
	g.tdecl << '  uint8_t* ${sr.bp} = 0; int64_t ${sr.bc} = 0; int64_t ${sr.bf} = 0; cxs ${sr.bh} = {0, 0};'
	g.b.writeln('  ${sr.bp} = 0; ${sr.bc} = 0; ${sr.bf} = 0;')
	g.fid++
	fmk := 'fm${g.fid}'
	g.tdecl << '  int64_t ${fmk}[5];'
	g.b.writeln('  ctx->mark(ctx->arena, ${fmk});')
	sr.mk = fmk
	saved := g.st.clone()
	g.b.writeln(head)
	g.b.writeln(sig_poll(idx))
	g.st.delete(abs)
	g.srecs[abs] = sr
	g.write_slot(n.slots[1], ti, item)
	g.loops = []NLoop{}
	hosts_before_step := g.hosts.len
	g.hold, g.hnode = 0, unsafe { nil }
	g.fstep++
	_, bt := g.gen(n.kids[2])
	g.fstep = sfstep
	g.hold, g.hnode = shold, shnode
	g.loops = saved_loops
	g.srecs.delete(abs)
	if !g.ok || !sr.done || !ty_eq(bt, it) {
		if native_trace {
			why := if g.why != '' { g.why } else { 'the step' }
			native_tr('cx-native: reduce record in C variables dropped (' + why + ')')
		}
		g.undo(sp)
		g.neff, g.ncatch = nf, nc
		return false
	}
	// the buffer's field is not copied at a release: its bytes sit below the
	// mark (gen_srec_tail marks again after each buffer), and the step's
	// append has run by now, so the field is the buffer's own text — a header
	// the release freed is made again (a grown text was otherwise copied at
	// every step once it passed the release's threshold: the fold stayed
	// O(N²))
	mut ctys := []&NTy{}
	mut cvals := []string{}
	for i, ft in it.fts {
		if i != sr.bi {
			ctys << ft
			cvals << sr.vars[i]
		}
	}
	mut post := ''
	if sr.bi >= 0 && !sr.reuse {
		bv := sr.vars[sr.bi]
		post = '  ${bv} = (cxs*)cxn_alloc(ctx, 16); if (!${bv}) return 1; ${bv}->n = ${sr.bf}; ${bv}->p = ${sr.bp};'
	}
	g.loop_compact(NLoop{
		mk:    fmk
		types: ctys
		force: g.hosts.len > hosts_before_step && ty_has_str(it)
		post:  post
	}, cvals)
	if tail != '' {
		g.b.writeln(tail)
	}
	g.b.writeln('  }')
	g.st = saved.clone()
	if sr.bi >= 0 && sr.reuse {
		// the fold's own header does not outlive the function's frame
		v := sr.vars[sr.bi]
		g.b.writeln('  if (${v} == &${sr.bh}) { cxs* h_ = (cxs*)cxn_alloc(ctx, 16); if (!h_) return 1; h_->n = ${sr.bh}.n; h_->p = ${sr.bh}.p; ${v} = h_; }')
	}
	g.b.writeln('  ${acc} = (uint64_t*)cxn_alloc(ctx, ${8 * it.fts.len}); if (!${acc}) return 1;')
	for i, ft in it.fts {
		g.b.writeln('  ${acc}[${i}] = ${enc(sr.vars[i], ft)};')
	}
	if native_trace {
		mut what := ''
		if sr.bi >= 0 {
			what = ', field ' + it.keys[sr.bi] + ' appended in a buffer'
			if sr.reuse {
				what += ' (its own header)'
			}
		}
		native_tr('cx-native: reduce record in C variables' + what)
	}
	return true
}

// srec_append_kid: KID, field I's value in the answer of a fold kept in C
// variables (SR), is [$concat ACC.F X…] with F that field — the builtin's own
// call (no def or binding of the name, not the fused join's shape), one to
// seven X.
fn (g &NGen) srec_append_kid(kid &CN, sr &NSRec, i int) bool {
	if kid.k != .call_b || kid.name != 'concat' || kid.kids.len < 2 || kid.kids.len > 8
		|| kid.c.keys.len > 0 || concat_jfat_at(kid) >= 0 {
		return false
	}
	if !isnil(g.ds) && ('concat' in g.ds.closures || 'concat' in g.ds.bindings) {
		return false
	}
	f := kid.kids[0]
	if f.k != .path || f.kids.len != 1 || f.c.kinds.len > 0 || f.kids[0].k != .local
		|| f.steps.len != 1 || f.steps[0].kind != .member || f.steps[0].name_kind != ''
		|| f.steps[0].name != sr.ty.keys[i] {
		return false
	}
	o := g.srecs[f.kids[0].slot + g.soff] or { return false }
	return voidptr(o) == voidptr(sr)
}

// gen_srec_tail generates the answer N (a record literal) of a fold's step
// whose accumulator SR is kept in C variables (gen_fold_srec): every value
// read, in order, then the fields assigned — the record itself is never
// allocated. The first string field written [$concat ACC.F X…] is appended
// in the fold's buffer: in place while the field's text is the buffer's own
// (its bytes the buffer's, its length the fill) and the X fit, else in a
// fresh buffer of twice the new length (64 bytes at least) the text is copied
// into once. The answer's expression is unused (the fields are the answer).
fn (mut g NGen) gen_srec_tail(n &CN, mut sr NSRec) (string, &NTy) {
	if n.kids.len != sr.ty.fts.len || n.c.keys != sr.ty.keys {
		return g.fail()
	}
	mut tvs := []string{len: n.kids.len}
	mut xs := []string{}
	mut bi := -1
	for i, kid in n.kids {
		if n.c.kinds[i] != 'string' {
			return g.fail()
		}
		ft := sr.ty.fts[i]
		if bi < 0 && ft.k == .str && g.srec_append_kid(kid, sr, i) {
			g.host_name('concat')
			if !g.ok {
				return g.fail()
			}
			for xk in kid.kids[1..] {
				xv, xt := g.gen(xk)
				if !g.ok || xt.k != .str || xt.errv || xt.merr {
					if g.ok {
						g.why = 'a fold buffer\'s appended value is no string'
					}
					return g.fail()
				}
				x := g.t(nty(.str))
				g.b.writeln('  ${x} = ${xv};')
				xs << x
			}
			bi = i
			tvs[i] = g.t(nty(.str))
			continue
		}
		v, t := if g.fstep > 0 && g.hold == 0 { g.gen(kid) } else { g.gen_held(kid) }
		if !g.ok || t.k == .never || !ty_eq(t, ft) || t.errv || t.merr {
			if g.ok {
				g.why = 'a fold record\'s field changes its shape'
			}
			return g.fail()
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		tvs[i] = tv
	}
	if bi >= 0 {
		// no other read of the field in the step: the fold's own header
		reuse := sr.reads[bi] == 0
		a := sr.vars[bi]
		g.b.writeln('  { cxs* a_ = ${a}; int64_t x_ = ${xs.map('${it}->n').join(' + ')};')
		g.b.writeln('    if (!(${sr.bp} && a_->p == ${sr.bp} && a_->n == ${sr.bf} && x_ <= ${sr.bc} - ${sr.bf})) {')
		g.b.writeln('      int64_t c_ = 2 * (a_->n + x_); if (c_ < 64) c_ = 64;')
		g.b.writeln('      uint8_t* b_ = (uint8_t*)cxn_alloc(ctx, c_); if (!b_) return 1;')
		g.b.writeln('      if (a_->n) memcpy(b_, a_->p, (size_t)a_->n);')
		g.b.writeln('      ${sr.bp} = b_; ${sr.bc} = c_; ${sr.bf} = a_->n; ctx->mark(ctx->arena, ${sr.mk}); }')
		for x in xs {
			g.b.writeln('    { const uint8_t* s_ = ${x}->p; int64_t m_ = ${x}->n; uint8_t* d_ = ${sr.bp} + ${sr.bf}; if (m_ <= 16) { int64_t k_; for (k_ = 0; k_ < m_; k_++) d_[k_] = s_[k_]; } else memcpy(d_, s_, (size_t)m_); ${sr.bf} += m_; }')
		}
		if reuse {
			g.b.writeln('    ${sr.bh}.n = ${sr.bf}; ${sr.bh}.p = ${sr.bp}; ${tvs[bi]} = &${sr.bh}; }')
		} else {
			g.b.writeln('    ${tvs[bi]} = (cxs*)cxn_alloc(ctx, 16); if (!${tvs[bi]}) return 1; ${tvs[bi]}->n = ${sr.bf}; ${tvs[bi]}->p = ${sr.bp}; }')
		}
		sr.bi = bi
		sr.reuse = reuse
	}
	for i, tv in tvs {
		g.b.writeln('  ${sr.vars[i]} = ${tv};')
	}
	sr.done = true
	return '0', &NTy{
		k:    .rec
		keys: n.c.keys.clone()
		fts:  sr.ty.fts.clone()
	}
}

// NOwn is reduce_owned's walk over a fold's step: acc the reads of the
// accumulator it accepts, mutated once the step's put over the accumulator
// has been passed in evaluation order, depth and inl the inline depth and
// chain as gen_call_d keeps them, root and nrsig the def being generated
// (a call of it is a C call of the function, never an inline).
struct NOwn {
mut:
	ok      bool = true
	mutated bool
	depth   int
	inl     []voidptr
	root    voidptr
	nrsig   int
	acc     map[voidptr]bool
	// NRip (records in place): rip while the step stays inside it; snapf
	// the frames' slots bound by a [?let] to an [$array:get] of the
	// accumulator (the get's CN); snaps those gets; in_snap while such a get
	// is walked; evs the member reads of those names and the puts over the
	// accumulator, in evaluation order
	rip     bool = true
	snapf   []map[int]voidptr
	snaps   map[voidptr]bool
	in_snap bool
	evs     []NRipEv
}

// NRipEv is one event of NRip's walk: a member read FIELD of the name bound
// by the get BIND, or (PUT set) a put whose literal is LIT
struct NRipEv {
	bind  voidptr
	field string
	put   voidptr
	lit   &CN = unsafe { nil }
	// same: per member of LIT, the get whose name's same member it copies
	// (nil when it copies none)
	same []voidptr
}

// reduce_owned proves the fold N owns its accumulator through the step
// (cx-private#1934 lever 4; code.md §8.10.6: the step's answer is the next
// accumulator, and nothing else of a step survives it): on every path the
// step answers the accumulator itself or an [$array:put] over it — through
// [?let] tails, [?if] arms and the pure defs gen_call_d inlines, a
// parameter bound to it counted as it — and every other read of it is the
// array of an [$array:get] or [$array:size], a [?let] name bound to it or
// an inlined call's argument, none after the put in evaluation order (the
// put's own index and value are evaluated before it writes). A read
// anywhere else (a host call's argument, a collection literal, a loop
// name, a comprehension's source, a [?match]) leaves the fold plain. The
// init is the caller's value: the fold copies it once before the first
// step. True when the proof holds and the step writes at least once.
fn (mut g NGen) reduce_owned(n &CN) bool {
	if n.kids.len != 3 || n.slots.len < 2 {
		return false
	}
	mut w := NOwn{
		depth: g.depth
		inl:   g.inl.clone()
		root:  g.root
		nrsig: g.rsig.len
	}
	w.snapf << map[int]voidptr{}
	w.walk(n.kids[2], [n.slots[0]], g.ds, true)
	if !w.ok || !w.mutated {
		return false
	}
	for k, _ in w.acc {
		g.own_acc[k] = true
	}
	if w.rip {
		w.rip_finish(mut g, n)
	}
	return true
}

// rip_finish records NRip's answer for the fold N: each put's checks — the
// gets whose names are read after it at a member its literal does not copy
// from that name — and the gets themselves (records in place, cx-private#1934)
fn (w &NOwn) rip_finish(mut g NGen, n &CN) {
	mut any := false
	for i, ev in w.evs {
		if isnil(ev.put) {
			continue
		}
		mut checks := []voidptr{}
		for later in w.evs[i + 1..] {
			if !isnil(later.put) || later.bind in checks {
				continue
			}
			k := ev.lit.c.keys.index(later.field)
			if k >= 0 && ev.same[k] == later.bind {
				// the member written is the one read: unchanged
				continue
			}
			checks << later.bind
		}
		g.rip_puts[ev.put] = NRipPut{
			fold:   voidptr(n)
			checks: checks
		}
		any = true
	}
	if !any {
		return
	}
	for k, _ in w.snaps {
		g.rip_snaps[k] = true
	}
	g.rip_folds[voidptr(n)] = true
}

// rip_get: N is an [$array:get] of the accumulator (slots OWNED)
fn (w &NOwn) rip_get(n &CN, owned []int, ds &Scope) bool {
	if n.k != .call_d || n.kids.len != 2 || n.c.keys.len > 0 || isnil(ds) || n.name in ds.bindings {
		return false
	}
	a := n.kids[0]
	if a.k != .local || a.slot !in owned {
		return false
	}
	clp := scope_closure_ptr(ds, n.name)
	if isnil(clp) {
		return false
	}
	cl := *clp
	tgt := native_forward_target(&cl) or { return false }
	return tgt == 'arr-get' && !n_shadowed(cl.defining_scope, tgt)
}

// rip_put records the put P over the accumulator, its literal LIT (NRip)
fn (mut w NOwn) rip_put(p &CN, lit &CN) {
	if lit.k != .map_ {
		// a record that is not a literal may be one the step holds
		w.rip = false
		return
	}
	mut same := []voidptr{}
	for i, k in lit.c.keys {
		kid := lit.kids[i]
		mut b := unsafe { voidptr(nil) }
		if kid.k == .path && kid.kids.len == 1 && kid.kids[0].k == .local && kid.steps.len == 1
			&& kid.steps[0].kind == .member && kid.steps[0].name_kind == '' && kid.steps[0].name == k {
			b = w.snapf.last()[kid.kids[0].slot] or { unsafe { nil } }
		}
		same << b
	}
	w.evs << NRipEv{
		put:  voidptr(p)
		lit:  lit
		same: same
	}
}

// walk visits N in evaluation order; OWNED the slots of the def in hand
// that hold the accumulator; ANSWER when N's value is the step's answer.
fn (mut w NOwn) walk(n &CN, owned []int, ds &Scope, answer bool) {
	if !w.ok || isnil(n) {
		return
	}
	match n.k {
		.local {
			if n.slot in w.snapf.last() {
				// a record of the accumulator used whole: NRip leaves
				w.rip = false
			}
			if n.slot in owned {
				// the accumulator handed on as it is
				if !answer || w.mutated {
					w.ok = false
					return
				}
				w.acc[voidptr(n)] = true
			} else if answer {
				// another value (an item) would be the next accumulator
				w.ok = false
			}
		}
		.let_ {
			mut o := owned.clone()
			for i, s in n.slots {
				kid := n.kids[i]
				if kid.k == .local && kid.slot in owned {
					if w.mutated {
						w.ok = false
						return
					}
					w.acc[voidptr(kid)] = true
					o << s
					w.snapf[w.snapf.len - 1].delete(s)
				} else if w.rip_get(kid, owned, ds) {
					w.in_snap = true
					w.walk(kid, o, ds, false)
					w.in_snap = false
					w.snapf[w.snapf.len - 1][s] = voidptr(kid)
					w.snaps[voidptr(kid)] = true
				} else {
					w.walk(kid, o, ds, false)
					w.snapf[w.snapf.len - 1].delete(s)
				}
			}
			w.walk(n.kids[n.kids.len - 1], o, ds, answer)
		}
		.if_ {
			if n.kids.len != 3 {
				w.ok = false
				return
			}
			w.walk(n.kids[0], owned, ds, false)
			m := w.mutated
			w.walk(n.kids[1], owned, ds, answer)
			m1 := w.mutated
			w.mutated = m
			w.walk(n.kids[2], owned, ds, answer)
			w.mutated = w.mutated || m1
		}
		.call_d {
			w.call(n, owned, ds, answer)
		}
		.path {
			if answer {
				w.ok = false
				return
			}
			a := n.kids[0]
			if a.k == .local && a.slot in w.snapf.last() {
				if n.steps.len >= 1 && n.steps[0].kind == .member && n.steps[0].name_kind == '' {
					w.evs << NRipEv{
						bind:  w.snapf.last()[a.slot] or { unsafe { nil } }
						field: n.steps[0].name
					}
				} else {
					w.rip = false
				}
				return
			}
			for kid in n.kids {
				w.walk(kid, owned, ds, false)
			}
		}
		else {
			if answer {
				w.ok = false
				return
			}
			for kid in n.kids {
				w.walk(kid, owned, ds, false)
			}
			if !isnil(n.fr) {
				for st in n.fr.steps {
					w.walk(st.expr, owned, ds, false)
					w.walk(st.skip, owned, ds, false)
					w.walk(st.chunk, owned, ds, false)
				}
				w.walk(n.fr.yield, owned, ds, false)
			}
		}
	}
}

// call walks a def call as gen_call_d would generate it: the array of a
// forwarded [$array:put] (the write), of an [$array:get] / [$array:size]
// (a read), an inlined pure def's body with the parameters bound to the
// accumulator; any other call takes its arguments as values (a bare read
// of the accumulator among them fails the proof).
fn (mut w NOwn) call(n &CN, owned []int, ds &Scope, answer bool) {
	if isnil(ds) || n.c.keys.len > 0 || n.name in ds.bindings {
		w.ok = false
		return
	}
	clp := scope_closure_ptr(ds, n.name) // cx-private#1934: a QName through the alias
	if isnil(clp) {
		w.ok = false
		return
	}
	cl := *clp
	plain := !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
		&& cl.captured_len() == 0
	self := !isnil(cl.compiled()) && voidptr(cl.compiled()) == w.root && plain
		&& cl.returns_type == '' && n.kids.len == w.nrsig
	if !self && cl.builtin_name == '' && plain && cl.params.len == n.kids.len {
		if tgt := native_forward_target(&cl) {
			if !n_shadowed(cl.defining_scope, tgt) && tgt == 'arr-put' && n.kids.len == 3 {
				a := n.kids[0]
				if a.k == .local && a.slot in owned {
					if !answer || w.mutated {
						w.ok = false
						return
					}
					w.acc[voidptr(a)] = true
					w.walk(n.kids[1], owned, ds, false)
					w.walk(n.kids[2], owned, ds, false)
					w.rip_put(n, n.kids[2])
					w.mutated = true
					return
				}
				// a put nested in a put: the inner one may be over the accumulator
				w.walk(a, owned, ds, answer)
				w.walk(n.kids[1], owned, ds, false)
				w.walk(n.kids[2], owned, ds, false)
				if answer {
					w.rip_put(n, n.kids[2])
				}
				return
			}
			if !n_shadowed(cl.defining_scope, tgt) && tgt in ['arr-get', 'arr-size'] && n.kids.len >= 1 {
				if answer {
					w.ok = false
					return
				}
				a := n.kids[0]
				if a.k == .local && a.slot in owned {
					if w.mutated {
						w.ok = false
						return
					}
					w.acc[voidptr(a)] = true
					if tgt == 'arr-get' && !w.in_snap {
						// a record of the accumulator read elsewhere than a
						// [?let] name's: NRip leaves
						w.rip = false
					}
				} else {
					w.walk(a, owned, ds, false)
				}
				in_snap := w.in_snap
				w.in_snap = false
				for kid in n.kids[1..] {
					w.walk(kid, owned, ds, false)
				}
				w.in_snap = in_snap
				return
			}
		}
	}
	inl_ok := !self && plain && cl.returns_type == '' && !isnil(cl.compiled())
		&& !isnil(cl.compiled().root) && cl.compiled().nparam == n.kids.len
		&& cl.partial_target().len == 0 && cl.operator_head() == '' && cl.builtin_name == ''
		&& w.depth < 6 && voidptr(cl.compiled()) !in w.inl
		&& !cn_calls_name(cl.compiled().root, n.name)
	if !inl_ok {
		if answer {
			w.ok = false
			return
		}
		for kid in n.kids {
			w.walk(kid, owned, ds, false)
		}
		return
	}
	mut mapped := []int{}
	for i, kid in n.kids {
		if kid.k == .local && kid.slot in owned {
			if w.mutated {
				w.ok = false
				return
			}
			mapped << i
		} else {
			w.walk(kid, owned, ds, false)
		}
	}
	if mapped.len == 0 {
		if answer {
			w.ok = false
		}
		return
	}
	w.depth++
	w.inl << voidptr(cl.compiled())
	w.snapf << map[int]voidptr{}
	in_snap := w.in_snap
	w.in_snap = false
	w.walk(cl.compiled().root, mapped, cl.defining_scope, answer)
	w.in_snap = in_snap
	w.snapf.delete_last()
	w.inl.delete_last()
	w.depth--
}

// str_windows_call: N is a call of a def forwarding to the strings module's
// str-windows with its two arguments (cx-stdlib/strings' windows; cx-private#2046,
// family A: k-nucleotide's k-mers) — a native loop walks its windows in place
// (gen_windows_head), where the call itself answers a lazy iterator native
// code cannot hold
fn (mut g NGen) str_windows_call(n &CN) bool {
	if isnil(n) || n.k != .call_d || n.kids.len != 2 || n.c.keys.len > 0
		|| isnil(g.ds) || (!isnil(g.cap) && n.name in *g.cap) {
		return false
	}
	clp := scope_closure_ptr(g.ds, n.name)
	if isnil(clp) {
		return false
	}
	cl := *clp
	if cl.declared_impure || cl.has_effects || cl.is_idempotent || cl.is_memo
		|| cl.captured_len() > 0 || cl.params.len != 2 || cl.builtin_name != ''
		|| cl.partial_target().len > 0 || cl.operator_head() != '' {
		return false
	}
	tgt := native_forward_target(&cl) or { return false }
	return tgt == 'str-windows' && !n_shadowed(cl.defining_scope, tgt)
}

// gen_windows_head opens a native loop over the windows of K bytes of the
// string S of the call N (str_windows_call), as str-windows answers them for an
// ASCII string: none when K < 1 or K is past the length, else the windows at
// 0 … len - K in order. A string with a byte past ASCII leaves the run (its
// windows are runes, built once by the walker). The window is the one header
// HDR, rewritten each step over S's own bytes — no window is allocated; a
// consumer that keeps one copies the header (the caller's rule). It answers
// the loop index's C name (the window's offset); the caller closes the loop.
fn (mut g NGen) gen_windows_head(n &CN, hdr string) ?string {
	sv, st := g.gen(n.kids[0])
	if !g.ok || st.k != .str {
		return none
	}
	kv, kt := g.gen(n.kids[1])
	if !g.ok || kt.k != .i64_ {
		return none
	}
	ws := g.t(nty(.str))
	wk := g.t(nty(.i64_))
	wn := g.t(nty(.i64_))
	ii := g.t(nty(.i64_))
	g.b.writeln('  ${ws} = ${sv}; ${wk} = ${kv}; ${wn} = (${wk} < 1 || ${wk} > ${ws}->n) ? 0 : ${ws}->n - ${wk} + 1;')
	g.b.writeln('  if (${wn} > 0) { for (${ii} = 0; ${ii} < ${ws}->n; ${ii}++) if (${ws}->p[${ii}] & 0x80) return 1; }')
	g.b.writeln('  for (${ii} = 0; ${ii} < ${wn}; ${ii}++) {')
	g.b.writeln(sig_poll('${ii}'))
	g.b.writeln('  ${hdr}.n = ${wk}; ${hdr}.p = ${ws}->p + ${ii};')
	return ii
}

// windows_gen_keeps_none: in the comprehension F, the window slot WS of its
// generator step SI is read by nothing that could keep it — every later step a
// [where] building no closure, the yield either the window itself (copied
// when yielded) or a form that does not read it
fn windows_gen_keeps_none(f &CFor, si int, ws int) bool {
	for j in si + 1 .. f.steps.len {
		st := f.steps[j]
		if st.kind != .filter || cn_builds_closure(st.expr) {
			return false
		}
	}
	if isnil(f.yield) {
		return false
	}
	if f.yield.k == .local && f.yield.slot == ws {
		return true
	}
	return !cn_reads_slot(f.yield, ws) && !cn_builds_closure(f.yield)
}

// gen_for_group_order is a comprehension of the narrow shape
// [?for [in $m S] [group-by $m] [order-by K …] [yield Y]] over a native
// collection S of ints or strings (cx-private#2046: k-nucleotide's
// frequency-table), as the compiled tree's for_barriers answers it: the groups
// of equal items in first-appearance order, each its first item, its key and
// $count; then a stable merge sort of the groups by the order-by keys, each an
// int or a string (ints by value, strings by their bytes, as node_compare
// orders two plain strings; desc reverses a key), ties keeping their order;
// then Y per group. Any other shape — another clause, a key that is not the
// item, $group read, a key or a yield of another kind, a bound — is refused,
// as before. Kept out of gen_for (cli.order places it).
@[noinline]
fn (mut g NGen) gen_for_group_order(f &CFor) (string, &NTy) {
	why := 'for_ with an [order-by] / [group-by]'
	g0, gb, ob := f.steps[0], f.steps[1], f.steps[2]
	if g0.kind != .gen || !isnil(g0.skip) || !isnil(g0.chunk) || g0.slots.len != 1 || isnil(gb.bar)
		|| !gb.bar.group || gb.bar.need_group || ob.kind != .barrier || isnil(ob.bar) || ob.bar.group
		|| ob.bar.keys.len == 0 || ob.bar.keys.len != ob.bar.descs.len || f.take >= 0
		|| f.ptake >= 0 || voidptr(f) == g.sink || isnil(gb.bar.gkey) || gb.bar.gkey.k != .local
		|| gb.bar.gkey.slot != g0.slots[0] || gb.bar.bslots != [g0.slots[0]] {
		if g.why == '' {
			g.why = why
		}
		return g.fail()
	}
	gs := gb.bar.group_slot
	for k in ob.bar.keys {
		if cn_reads_slot(k, gs) {
			g.why = why
			return g.fail()
		}
	}
	if cn_reads_slot(f.yield, gs) {
		g.why = why
		return g.fail()
	}
	// a windows source (cx-private#2046, family A: k-nucleotide's
	// frequency-table over [$str:windows $dna $k]): walked in place
	// (gen_windows_head), each window hashed and compared over the string's own
	// bytes, a header allocated for a new group's first window only; the
	// tables grow with the groups, never sized by the window count
	win := g.str_windows_call(g0.expr)
	mut et := nty(.str)
	mut src := ''
	mut n := ''
	if !win {
		sv, ts := g.gen(g0.expr)
		if !g.ok || ts.k != .arr || isnil(ts.elem) || (ts.elem.k != .i64_ && ts.elem.k != .str) {
			if g.why == '' {
				g.why = why
			}
			return g.fail()
		}
		et = ts.elem
		src = g.t(ts)
		g.b.writeln('  ${src} = ${sv};')
	}
	isstr := et.k == .str
	g.fid++
	id := g.fid
	saved := g.st.clone()
	n = g.t(nty(.i64_))
	hc := g.t(nty(.i64_))
	ng := g.t(nty(.i64_))
	i := g.t(nty(.i64_))
	h := g.t(nty(.i64_))
	g.tdecl << '  int64_t* ht${id} = 0; uint64_t* gk${id} = 0; int64_t* gc${id} = 0; int64_t* ix${id} = 0; int64_t* bx${id} = 0;'
	if win {
		// cx-private#2121 (S4a, P3): the count is a helper of its own
		// (native_wgc_helpers) — a window of at most 8 bytes is its bytes
		// packed in a u64, rolled one byte a step (no hash over the bytes, no
		// compare through the group's header; at most 2 bytes a direct
		// table). Read at run time: CX_NATIVE_WIN_PACK=0 hashes and compares
		// the bytes (one binary, both arms). The groups' headers then point
		// into the string, as before
		if 'cxn_wgc' !in g.helpers {
			g.helpers['cxn_wgc'] = true
			g.sdecl << native_wgc_helpers
		}
		if native_trace {
			native_tr('cx-native: windows group count: a packed key a window up to 8 bytes (no memcmp; CX_NATIVE_WIN_PACK=0 the byte hash)')
		}
		sv, st := g.gen(g0.expr.kids[0])
		if !g.ok || st.k != .str {
			g.st = saved.clone()
			if g.why == '' {
				g.why = why
			}
			return g.fail()
		}
		kv, kt := g.gen(g0.expr.kids[1])
		if !g.ok || kt.k != .i64_ {
			g.st = saved.clone()
			if g.why == '' {
				g.why = why
			}
			return g.fail()
		}
		ws := g.t(nty(.str))
		wk := g.t(nty(.i64_))
		wn := g.t(nty(.i64_))
		g.tdecl << '  cxn_wt wt${id}; cxs* wd${id} = 0;'
		g.b.writeln('  ${ws} = ${sv}; ${wk} = ${kv}; ${wn} = (${wk} < 1 || ${wk} > ${ws}->n) ? 0 : ${ws}->n - ${wk} + 1;')
		g.b.writeln('  if (${wn} > 0 && cxn_asc(${ws}->p, ${ws}->n) < ${ws}->n) return 1;')
		g.b.writeln('  if (cxn_wgc(ctx, ${ws}->p, ${wk}, ${wn}, &wt${id})) return 1;')
		g.b.writeln('  ${ng} = wt${id}.ng;')
		g.b.writeln('  gk${id} = (uint64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); gc${id} = (int64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); wd${id} = (cxs*)cxn_alloc(ctx, 16 * (${ng} + 1));')
		g.b.writeln('  if (!gk${id} || !gc${id} || !wd${id}) { cxn_wt_free(&wt${id}); return 1; }')
		g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) { wd${id}[${i}].n = ${wk}; wd${id}[${i}].p = ${ws}->p + wt${id}.first[${i}]; gk${id}[${i}] = (uint64_t)(uintptr_t)&wd${id}[${i}]; gc${id}[${i}] = wt${id}.cnt[${i}]; }')
		g.b.writeln('  cxn_wt_free(&wt${id});')
		g.b.writeln('  ${n} = ${ng};')
		_ = hc
		_ = h
	} else {
		g.b.writeln('  ${n} = ${src}->n; ${hc} = 8; while (${hc} < 2 * ${n}) ${hc} *= 2; ${ng} = 0;')
		g.b.writeln('  ht${id} = (int64_t*)cxn_alloc(ctx, 8 * ${hc}); gk${id} = (uint64_t*)cxn_alloc(ctx, 8 * (${n} + 1)); gc${id} = (int64_t*)cxn_alloc(ctx, 8 * (${n} + 1));')
		g.b.writeln('  if (!ht${id} || !gk${id} || !gc${id}) return 1;')
		g.b.writeln('  memset(ht${id}, 0, 8 * (size_t)${hc});')
		// loop 1: the partition, first appearance order
		g.b.writeln('  for (${i} = 0; ${i} < ${n}; ${i}++) {')
		g.b.writeln(sig_poll('${i}'))
		g.b.writeln('  { uint64_t x_ = ${src}->d[${i}]; uint64_t hv_ = 1469598103934665603ULL;')
		if isstr {
			g.b.writeln('  { cxs* s_ = (cxs*)(uintptr_t)x_; int64_t q_; for (q_ = 0; q_ < s_->n; q_++) { hv_ ^= s_->p[q_]; hv_ *= 1099511628211ULL; } }')
		} else {
			g.b.writeln('  hv_ ^= x_; hv_ *= 1099511628211ULL; hv_ ^= hv_ >> 29;')
		}
		g.b.writeln('  ${h} = (int64_t)(hv_ & (uint64_t)(${hc} - 1));')
		eq := if isstr {
			'(((cxs*)(uintptr_t)gk${id}[ht${id}[${h}] - 1])->n == ((cxs*)(uintptr_t)x_)->n && memcmp(((cxs*)(uintptr_t)gk${id}[ht${id}[${h}] - 1])->p, ((cxs*)(uintptr_t)x_)->p, (size_t)((cxs*)(uintptr_t)x_)->n) == 0)'
		} else {
			'(gk${id}[ht${id}[${h}] - 1] == x_)'
		}
		g.b.writeln('  while (ht${id}[${h}] && !${eq}) ${h} = (${h} + 1) & (${hc} - 1);')
		g.b.writeln('  if (ht${id}[${h}]) gc${id}[ht${id}[${h}] - 1]++; else { gk${id}[${ng}] = x_; gc${id}[${ng}] = 1; ${ng}++; ht${id}[${h}] = ${ng}; } }')
		g.b.writeln('  }')
	}
	// the sort's index arrays, sized by the groups
	g.b.writeln('  ix${id} = (int64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); bx${id} = (int64_t*)cxn_alloc(ctx, 8 * (${ng} + 1));')
	g.b.writeln('  if (!ix${id} || !bx${id}) return 1;')
	// the group's bindings: its first item (the key), $key, $count
	bind := fn [mut g, id, et, g0, gb] (gi string) {
		g.write_slot(g0.slots[0], et, dec('gk${id}[${gi}]', et))
		if gb.bar.key_slot >= 0 {
			g.write_slot(gb.bar.key_slot, et, dec('gk${id}[${gi}]', et))
		}
		if gb.bar.count_slot >= 0 {
			g.write_slot(gb.bar.count_slot, nty(.i64_), 'gc${id}[${gi}]')
		}
	}
	// loop 2: each order-by key per group, an int or a string
	mut kts := []&NTy{}
	for kj, _ in ob.bar.keys {
		g.tdecl << '  uint64_t* kv${id}_${kj} = 0;'
		g.b.writeln('  kv${id}_${kj} = (uint64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); if (!kv${id}_${kj}) return 1;')
	}
	g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) {')
	bind(i)
	for kj, k in ob.bar.keys {
		kv, kt := g.gen(k)
		if !g.ok || (kt.k != .i64_ && kt.k != .str) {
			g.st = saved.clone()
			if g.why == '' {
				g.why = why
			}
			return g.fail()
		}
		kts << kt
		g.b.writeln('  kv${id}_${kj}[${i}] = ${enc(kv, kt)};')
	}
	g.b.writeln('  ix${id}[${i}] = ${i};')
	g.b.writeln('  }')
	// a < b on the keys (the right run wins only when strictly less: stable)
	mut lt := []string{}
	for kj, kt in kts {
		a := 'kv${id}_${kj}[ra_]'
		b := 'kv${id}_${kj}[rb_]'
		c := if kt.k == .i64_ {
			'(((int64_t)${a} < (int64_t)${b}) ? -1 : (((int64_t)${a} > (int64_t)${b}) ? 1 : 0))'
		} else {
			'cxn_scmp${id}((cxs*)(uintptr_t)${a}, (cxs*)(uintptr_t)${b})'
		}
		d := if ob.bar.descs[kj] { 'c_ > 0' } else { 'c_ < 0' }
		lt << '  if (!d_) { int c_ = ${c}; if (c_ != 0) { lt_ = ${d}; d_ = 1; } }'
	}
	if kts.any(it.k == .str) {
		g.sdecl << 'static int cxn_scmp${id}(const cxs* a, const cxs* b) { int64_t m = a->n < b->n ? a->n : b->n; int r = m ? memcmp(a->p, b->p, (size_t)m) : 0; if (r) return r < 0 ? -1 : 1; return a->n < b->n ? -1 : (a->n > b->n ? 1 : 0); }'
	}
	// loop 3: a bottom-up stable merge sort of the group indices
	g.b.writeln('  { int64_t w_, lo_, mi_, hi_, p_, q_, k_; for (w_ = 1; w_ < ${ng}; w_ *= 2) { for (lo_ = 0; lo_ < ${ng}; lo_ += 2 * w_) {')
	g.b.writeln('  mi_ = lo_ + w_ < ${ng} ? lo_ + w_ : ${ng}; hi_ = lo_ + 2 * w_ < ${ng} ? lo_ + 2 * w_ : ${ng}; p_ = lo_; q_ = mi_; k_ = lo_;')
	g.b.writeln('  while (p_ < mi_ && q_ < hi_) { int64_t ra_ = ix${id}[q_], rb_ = ix${id}[p_]; int lt_ = 0, d_ = 0;')
	for l in lt {
		g.b.writeln(l)
	}
	g.b.writeln('  if (lt_) bx${id}[k_++] = ix${id}[q_++]; else bx${id}[k_++] = ix${id}[p_++]; }')
	g.b.writeln('  while (p_ < mi_) bx${id}[k_++] = ix${id}[p_++]; while (q_ < hi_) bx${id}[k_++] = ix${id}[q_++]; }')
	g.b.writeln('  { int64_t* t_ = ix${id}; ix${id} = bx${id}; bx${id} = t_; } } }')
	// loop 4: the yield per group, in order
	out := 'o${id}'
	capv := 'oc${id}'
	g.tdecl << '  cxa* ${out} = 0; int64_t ${capv} = 0;'
	g.b.writeln('  ${out} = cxn_arr(ctx, 0); if (!${out}) return 1; ${capv} = 0;')
	g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) {')
	g.b.writeln(sig_poll('${i}'))
	gi := g.t(nty(.i64_))
	g.b.writeln('  ${gi} = ix${id}[${i}];')
	bind(gi)
	yv, yt := g.gen_held(f.yield)
	if !g.ok || yt.k == .never || yt.k == .arr || yt.k == .tup || yt.k == .opq || !native_no_errv([yt]) {
		g.st = saved.clone()
		if g.why == '' {
			g.why = why
		}
		return g.fail()
	}
	g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(yv, yt)})) return 1;')
	g.b.writeln('  }')
	g.st = saved.clone()
	return out, &NTy{
		k:     .arr
		elem:  yt
		array: f.oform == .array
		mark:  if f.oform == .array { arr_marker_name } else { '' }
	}
}

// NGcol: the group whose `$group/NAME` columns native code reads while
// gen_for_group_bind generates its keys and its yield (cx-core-code#273):
// the group's slot, the binders' names, each one's column (a C array of
// per-group sequences) and shape, and the C name of the group's index
@[heap]
struct NGcol {
	gs    int
	names []string
	cols  []string
	tys   []&NTy
mut:
	gi string
}

// for_group_bind_shape: F is [?for [in $x S] (filter|bind)* [group-by K]
// ([order-by …])? [yield Y]] with no bound — the index of its group barrier
fn for_group_bind_shape(f &CFor) ?int {
	if f.steps.len < 2 || f.take >= 0 || f.ptake >= 0 {
		return none
	}
	g0 := f.steps[0]
	if g0.kind != .gen || !isnil(g0.skip) || !isnil(g0.chunk) || g0.slots.len != 1 {
		return none
	}
	mut gi := -1
	for i := 1; i < f.steps.len; i++ {
		st := f.steps[i]
		if st.kind in [.filter, .bind] {
			if gi >= 0 {
				return none
			}
			continue
		}
		if st.kind != .barrier || isnil(st.bar) {
			return none
		}
		if st.bar.group {
			if gi >= 0 || isnil(st.bar.gkey) || st.bar.bnames.len != st.bar.bslots.len {
				return none
			}
			gi = i
		} else {
			if gi != i - 1 || i != f.steps.len - 1 || st.bar.keys.len == 0
				|| st.bar.keys.len != st.bar.descs.len {
				return none
			}
		}
	}
	if gi < 0 {
		return none
	}
	return gi
}

// cn_gcol_names collects the NAMEs of the `$group/NAME` reads in N over the
// group slot GS; false when N reads the group slot any other way
fn cn_gcol_names(n &CN, gs int, mut names []string) bool {
	if isnil(n) {
		return true
	}
	if n.k == .path && n.c.kinds.len == 1 && n.c.kinds[0] == 'gcol' && n.kids.len == 1
		&& n.kids[0].k == .local && n.kids[0].slot == gs && n.steps.len == 1 {
		if n.steps[0].name !in names {
			names << n.steps[0].name
		}
		return true
	}
	if n.k == .local && n.slot == gs {
		return false
	}
	for k in n.kids {
		if !cn_gcol_names(k, gs, mut names) {
			return false
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if !cn_gcol_names(st.expr, gs, mut names) || !cn_gcol_names(st.skip, gs, mut names)
				|| !cn_gcol_names(st.chunk, gs, mut names) {
				return false
			}
			if !isnil(st.bar) {
				if !cn_gcol_names(st.bar.gkey, gs, mut names) {
					return false
				}
				for k in st.bar.keys {
					if !cn_gcol_names(k, gs, mut names) {
						return false
					}
				}
			}
		}
		if !cn_gcol_names(n.fr.yield, gs, mut names) {
			return false
		}
	}
	return true
}

// group_key_kind: a group or order key's native shape — an int ('i'), a
// string ('s'), a sequence of ints ('I') or of strings ('S'); '' otherwise
fn group_key_kind(t &NTy) string {
	if isnil(t) {
		return ''
	}
	if t.k == .i64_ {
		return 'i'
	}
	if t.k == .str {
		return 's'
	}
	if t.k == .arr && !t.array && !isnil(t.elem) {
		if t.elem.k == .i64_ {
			return 'I'
		}
		if t.elem.k == .str {
			return 'S'
		}
	}
	return ''
}

// gen_for_group_bind is a comprehension [?for [in $x S] (filter|bind)*
// [group-by K] ([order-by O …])? [yield Y]] over a native collection S
// (cx-core-code#273, cx-private#1934 census item K: the cx pivots kernels'
// group-by — TPC-H q01's [group-by ($l.l_returnflag, $l.l_linestatus)]
// [order-by $key] over its binders, H2O g1q8's [group-by $r.id6]), as the
// compiled tree's for_barriers answers it. Loop 1 runs the steps before the
// barrier per item and partitions the items by K — an int, a string, or a
// sequence of either (hashed and compared member by member, as nodes_equal
// compares two sequences) — in first-appearance order, each group its key,
// its $count and, for each binder NAME the yield or the order keys read as
// `$group/NAME`, the column of the binder's values over its members in frame
// order (a native sequence, as exec_group_column answers it). An [order-by]
// then sorts the groups by its keys (each an int, a string or a sequence of
// either, member by member, a shorter prefix first; desc reverses a key) with
// a stable merge sort, ties keeping first-appearance order. Then Y per group,
// $key and $count bound. The item and the binders are read after the barrier
// through the columns only; any other read, key, yield or bound is refused.
@[noinline]
fn (mut g NGen) gen_for_group_bind(f &CFor, gix int) (string, &NTy) {
	why := 'for_ with an [order-by] / [group-by]'
	g0 := f.steps[0]
	gb := f.steps[gix].bar
	mut ob := unsafe { &CBar(nil) }
	if gix + 1 < f.steps.len {
		ob = f.steps[gix + 1].bar
	}
	gs := gb.group_slot
	mut names := []string{}
	if !cn_gcol_names(f.yield, gs, mut names) || cn_reads_slot(f.yield, g0.slots[0])
		|| gb.bslots.any(cn_reads_slot(f.yield, it)) {
		g.why = why
		return g.fail()
	}
	if !isnil(ob) {
		for k in ob.keys {
			if !cn_gcol_names(k, gs, mut names) || cn_reads_slot(k, g0.slots[0])
				|| gb.bslots.any(cn_reads_slot(k, it)) {
				g.why = why
				return g.fail()
			}
		}
	}
	mut bsl := []int{}
	for nm in names {
		bi := gb.bnames.index(nm)
		if bi < 0 {
			g.why = why
			return g.fail()
		}
		bsl << gb.bslots[bi]
	}
	sv, ts := g.gen(g0.expr)
	if !g.ok || ts.k != .arr || isnil(ts.elem) {
		if g.why == '' {
			g.why = why
		}
		return g.fail()
	}
	src := g.t(ts)
	g.b.writeln('  ${src} = ${sv};')
	g.fid++
	id := g.fid
	saved := g.st.clone()
	sgc := g.gcol
	bail := fn [mut g, saved, sgc, why] () (string, &NTy) {
		g.st = saved.clone()
		g.gcol = sgc
		if g.why == '' {
			g.why = why
		}
		return g.fail()
	}
	n := g.t(nty(.i64_))
	hc := g.t(nty(.i64_))
	ng := g.t(nty(.i64_))
	i := g.t(nty(.i64_))
	h := g.t(nty(.i64_))
	g.tdecl << '  int64_t* ht${id} = 0; uint64_t* gk${id} = 0; int64_t* gc${id} = 0; int64_t* ix${id} = 0; int64_t* bx${id} = 0;'
	mut cols := []string{}
	for ci, _ in names {
		g.tdecl << '  cxa** gb${id}_${ci} = 0; int64_t* gp${id}_${ci} = 0;'
		cols << 'gb${id}_${ci}'
	}
	g.b.writeln('  ${n} = ${src}->n; ${hc} = 8; while (${hc} < 2 * ${n}) ${hc} *= 2; ${ng} = 0;')
	g.b.writeln('  ht${id} = (int64_t*)cxn_alloc(ctx, 8 * ${hc}); gk${id} = (uint64_t*)cxn_alloc(ctx, 8 * (${n} + 1)); gc${id} = (int64_t*)cxn_alloc(ctx, 8 * (${n} + 1));')
	g.b.writeln('  if (!ht${id} || !gk${id} || !gc${id}) return 1;')
	for ci, _ in names {
		g.b.writeln('  gb${id}_${ci} = (cxa**)cxn_alloc(ctx, 8 * (${n} + 1)); gp${id}_${ci} = (int64_t*)cxn_alloc(ctx, 8 * (${n} + 1)); if (!gb${id}_${ci} || !gp${id}_${ci}) return 1;')
	}
	g.b.writeln('  memset(ht${id}, 0, 8 * (size_t)${hc});')
	// loop 1: the steps before the barrier per item, the key, the partition
	g.b.writeln('  for (${i} = 0; ${i} < ${n}; ${i}++) {')
	g.b.writeln('  if (*ctx->sig) return 1;')
	g.write_slot(g0.slots[0], ts.elem, dec('${src}->d[${i}]', ts.elem))
	mut close := 0
	for si in 1 .. gix {
		st := f.steps[si]
		if st.kind == .filter {
			pv, pt := g.gen(st.expr)
			if !g.ok || pt.k != .bool_ {
				return bail()
			}
			g.b.writeln('  if (${pv}) {')
			close++
		} else {
			bv, bt := g.gen_held(st.expr)
			if !g.ok || bt.k == .never {
				return bail()
			}
			g.write_slot(st.slots[0], bt, bv)
		}
	}
	kv, kt := g.gen(gb.gkey)
	kk := group_key_kind(kt)
	if !g.ok || kk == '' {
		return bail()
	}
	kw := g.t(kt)
	g.b.writeln('  ${kw} = ${kv};')
	g.b.writeln('  { uint64_t hv_ = 1469598103934665603ULL;')
	match kk {
		'i' {
			g.b.writeln('  hv_ ^= (uint64_t)(${kw}); hv_ *= 1099511628211ULL; hv_ ^= hv_ >> 29;')
		}
		's' {
			g.b.writeln('  { int64_t q_; for (q_ = 0; q_ < ${kw}->n; q_++) { hv_ ^= ${kw}->p[q_]; hv_ *= 1099511628211ULL; } }')
		}
		'S' {
			g.b.writeln('  { int64_t j_, q_; for (j_ = 0; j_ < ${kw}->n; j_++) { const cxs* s_ = (const cxs*)(uintptr_t)${kw}->d[j_]; for (q_ = 0; q_ < s_->n; q_++) { hv_ ^= s_->p[q_]; hv_ *= 1099511628211ULL; } hv_ ^= 0x1f; hv_ *= 1099511628211ULL; } }')
		}
		else {
			g.b.writeln('  { int64_t j_; for (j_ = 0; j_ < ${kw}->n; j_++) { hv_ ^= ${kw}->d[j_]; hv_ *= 1099511628211ULL; hv_ ^= hv_ >> 29; } }')
		}
	}
	// the keys' equality (nodes_equal over two sequences: member by member)
	keq := match kk {
		'i' {
			'return a == b;'
		}
		's' {
			'const cxs* x = (const cxs*)(uintptr_t)a; const cxs* y = (const cxs*)(uintptr_t)b; return x->n == y->n && (x->n == 0 || memcmp(x->p, y->p, (size_t)x->n) == 0);'
		}
		'S' {
			'const cxa* x = (const cxa*)(uintptr_t)a; const cxa* y = (const cxa*)(uintptr_t)b; int64_t j; if (x->n != y->n) return 0; for (j = 0; j < x->n; j++) { const cxs* p = (const cxs*)(uintptr_t)x->d[j]; const cxs* q = (const cxs*)(uintptr_t)y->d[j]; if (p->n != q->n || (p->n && memcmp(p->p, q->p, (size_t)p->n))) return 0; } return 1;'
		}
		else {
			'const cxa* x = (const cxa*)(uintptr_t)a; const cxa* y = (const cxa*)(uintptr_t)b; return x->n == y->n && (x->n == 0 || memcmp(x->d, y->d, (size_t)(8 * x->n)) == 0);'
		}
	}
	g.sdecl << 'static int cxn_keq${id}(uint64_t a, uint64_t b) { ${keq} }'
	g.b.writeln('  ${h} = (int64_t)(hv_ & (uint64_t)(${hc} - 1));')
	g.b.writeln('  while (ht${id}[${h}] && !cxn_keq${id}(gk${id}[ht${id}[${h}] - 1], ${enc(kw, kt)})) ${h} = (${h} + 1) & (${hc} - 1);')
	mut ins := '  if (!ht${id}[${h}]) { gk${id}[${ng}] = ${enc(kw, kt)}; gc${id}[${ng}] = 0;'
	for ci, _ in names {
		ins += ' gb${id}_${ci}[${ng}] = cxn_arr(ctx, 0); if (!gb${id}_${ci}[${ng}]) return 1; gp${id}_${ci}[${ng}] = 0;'
	}
	ins += ' ${ng}++; ht${id}[${h}] = ${ng}; }'
	g.b.writeln(ins)
	gi1 := '(ht${id}[${h}] - 1)'
	g.b.writeln('  gc${id}[${gi1}]++;')
	mut tys := []&NTy{}
	for ci, _ in names {
		ty := g.sty(bsl[ci]) or { return bail() }
		if ty.k == .never || ty.k == .opq || ty.k == .tup {
			return bail()
		}
		tys << ty
		g.b.writeln('  if (cxn_push(ctx, gb${id}_${ci}[${gi1}], &gp${id}_${ci}[${gi1}], ${enc(g.read_slot(bsl[ci], ty), ty)})) return 1;')
	}
	g.b.writeln('  }')
	for _ in 0 .. close {
		g.b.write_string('  }')
	}
	g.b.writeln('')
	g.b.writeln('  }')
	// the sort's index arrays, sized by the groups
	g.b.writeln('  ix${id} = (int64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); bx${id} = (int64_t*)cxn_alloc(ctx, 8 * (${ng} + 1));')
	g.b.writeln('  if (!ix${id} || !bx${id}) return 1;')
	// the group's bindings: $key, $count; its columns through NGen.gcol
	bind := fn [mut g, id, kt, gb] (gi string) {
		if gb.key_slot >= 0 {
			g.write_slot(gb.key_slot, kt, dec('gk${id}[${gi}]', kt))
		}
		if gb.count_slot >= 0 {
			g.write_slot(gb.count_slot, nty(.i64_), 'gc${id}[${gi}]')
		}
	}
	g.gcol = &NGcol{
		gs:    gs
		names: names
		cols:  cols
		tys:   tys
		gi:    i
	}
	mut scmp := false
	if !isnil(ob) {
		// loop 2: each order-by key per group
		mut kts := []&NTy{}
		for kj, _ in ob.keys {
			g.tdecl << '  uint64_t* kv${id}_${kj} = 0;'
			g.b.writeln('  kv${id}_${kj} = (uint64_t*)cxn_alloc(ctx, 8 * (${ng} + 1)); if (!kv${id}_${kj}) return 1;')
		}
		g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) {')
		bind(i)
		for kj, k in ob.keys {
			okv, okt := g.gen(k)
			if !g.ok || group_key_kind(okt) == '' {
				return bail()
			}
			kts << okt
			g.b.writeln('  kv${id}_${kj}[${i}] = ${enc(okv, okt)};')
		}
		g.b.writeln('  ix${id}[${i}] = ${i};')
		g.b.writeln('  }')
		// a < b on the keys (the right run wins only when strictly less: stable)
		mut lt := []string{}
		mut acmp := false
		for kj, okt in kts {
			a := 'kv${id}_${kj}[ra_]'
			b := 'kv${id}_${kj}[rb_]'
			c := match group_key_kind(okt) {
				'i' {
					'(((int64_t)${a} < (int64_t)${b}) ? -1 : (((int64_t)${a} > (int64_t)${b}) ? 1 : 0))'
				}
				's' {
					scmp = true
					'cxn_scmp${id}((cxs*)(uintptr_t)${a}, (cxs*)(uintptr_t)${b})'
				}
				'S' {
					scmp = true
					acmp = true
					'cxn_acmp${id}((cxa*)(uintptr_t)${a}, (cxa*)(uintptr_t)${b}, 1)'
				}
				else {
					acmp = true
					'cxn_acmp${id}((cxa*)(uintptr_t)${a}, (cxa*)(uintptr_t)${b}, 0)'
				}
			}
			d := if ob.descs[kj] { 'c_ > 0' } else { 'c_ < 0' }
			lt << '  if (!d_) { int c_ = ${c}; if (c_ != 0) { lt_ = ${d}; d_ = 1; } }'
		}
		if scmp {
			g.sdecl << 'static int cxn_scmp${id}(const cxs* a, const cxs* b) { int64_t m = a->n < b->n ? a->n : b->n; int r = m ? memcmp(a->p, b->p, (size_t)m) : 0; if (r) return r < 0 ? -1 : 1; return a->n < b->n ? -1 : (a->n > b->n ? 1 : 0); }'
		}
		if acmp {
			// two sequences member by member, a shorter prefix first (node_compare's compound keys)
			sc := if scmp {
				'cxn_scmp${id}((const cxs*)(uintptr_t)a->d[i], (const cxs*)(uintptr_t)b->d[i])'
			} else {
				'0'
			}
			g.sdecl << 'static int cxn_acmp${id}(const cxa* a, const cxa* b, int s) { int64_t m = a->n < b->n ? a->n : b->n, i; for (i = 0; i < m; i++) { int c = s ? ${sc} : ((int64_t)a->d[i] < (int64_t)b->d[i] ? -1 : ((int64_t)a->d[i] > (int64_t)b->d[i] ? 1 : 0)); if (c) return c; } return a->n < b->n ? -1 : (a->n > b->n ? 1 : 0); }'
		}
		// loop 3: a bottom-up stable merge sort of the group indices
		g.b.writeln('  { int64_t w_, lo_, mi_, hi_, p_, q_, k_; for (w_ = 1; w_ < ${ng}; w_ *= 2) { for (lo_ = 0; lo_ < ${ng}; lo_ += 2 * w_) {')
		g.b.writeln('  mi_ = lo_ + w_ < ${ng} ? lo_ + w_ : ${ng}; hi_ = lo_ + 2 * w_ < ${ng} ? lo_ + 2 * w_ : ${ng}; p_ = lo_; q_ = mi_; k_ = lo_;')
		g.b.writeln('  while (p_ < mi_ && q_ < hi_) { int64_t ra_ = ix${id}[q_], rb_ = ix${id}[p_]; int lt_ = 0, d_ = 0;')
		for l in lt {
			g.b.writeln(l)
		}
		g.b.writeln('  if (lt_) bx${id}[k_++] = ix${id}[q_++]; else bx${id}[k_++] = ix${id}[p_++]; }')
		g.b.writeln('  while (p_ < mi_) bx${id}[k_++] = ix${id}[p_++]; while (q_ < hi_) bx${id}[k_++] = ix${id}[q_++]; }')
		g.b.writeln('  { int64_t* t_ = ix${id}; ix${id} = bx${id}; bx${id} = t_; } } }')
	} else {
		g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) ix${id}[${i}] = ${i};')
	}
	// loop 4: the yield per group, in order
	out := 'o${id}'
	capv := 'oc${id}'
	g.tdecl << '  cxa* ${out} = 0; int64_t ${capv} = 0;'
	g.b.writeln('  ${out} = cxn_arr(ctx, 0); if (!${out}) return 1; ${capv} = 0;')
	g.b.writeln('  for (${i} = 0; ${i} < ${ng}; ${i}++) {')
	g.b.writeln('  if (*ctx->sig) return 1;')
	gi := g.t(nty(.i64_))
	g.b.writeln('  ${gi} = ix${id}[${i}];')
	bind(gi)
	g.gcol.gi = gi
	yv, yt := g.gen_held(f.yield)
	if !g.ok || yt.k == .never || yt.k == .arr || yt.k == .tup || yt.k == .opq
		|| !native_no_errv([yt]) {
		return bail()
	}
	g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(yv, yt)})) return 1;')
	g.b.writeln('  }')
	g.st = saved.clone()
	g.gcol = sgc
	return out, &NTy{
		k:     .arr
		elem:  yt
		array: f.oform == .array
		mark:  if f.oform == .array { arr_marker_name } else { '' }
	}
}

// gen_for_segments is a [?for] whose one generator walks a `(…)` / `[…]`
// literal of items of more than one shape — scalars, strings or records, a
// [?splice]d native sequence adding its items (k-nucleotide main-lines' [par]
// map over (1, 2, [?splice $wanted]): the literal is the sequence the
// compiled tree builds, opaque to native code, and the loop was refused
// 'for_ over o', its map a compiled-tree site). The items are read in order
// first, as the walker builds the literal; then the body runs over each run
// of items of one shape, generated once per run with the item's own shape —
// a plain item once, a spliced sequence in a loop over its items — and every
// run's yield must be of one shape, collected in source order. A literal of
// one shape answers none (gen_for walks it as an array), as does any item
// or yield outside these shapes.
@[noinline]
fn (mut g NGen) gen_for_segments(f &CFor) (string, &NTy) {
	st := f.steps[0]
	n := st.expr
	rvals := g.map_values_src(n)
	if !rvals && (n.kids.len == 0 || n.kids.len > 16 || (n.c.kinds.len > 0
		&& n.c.kinds.len != n.kids.len)) {
		return g.fail()
	}
	mut tvs := []string{}
	mut itys := []&NTy{}
	mut spl := []bool{}
	mut one := true
	if rvals {
		// [$map:values R], R a native record (cx-private#2047: the cx pivots
		// queries' row printer, [?for [in $v [$map:values $a]] [yield
		// [$string $v]]]): its fields in the record's key order, the map's
		// entry order the walker's values answer — walked by runs of one
		// shape whatever their shapes (a record of one shape too: the call's
		// answer is no native sequence gen_for walks)
		rv, rt := g.gen(n.kids[0])
		if !g.ok || rt.k != .rec || rt.errv || rt.fts.len == 0 || rt.fts.len > 16 {
			return g.fail()
		}
		rvv := g.t(rt)
		g.b.writeln('  ${rvv} = ${rv};')
		for i, ft in rt.fts {
			if !(ft.scalar() || ft.k == .str || ft.k == .rec) || ft.errv {
				return g.fail()
			}
			tv := g.t(ft)
			g.b.writeln('  ${tv} = ${dec('(${rvv})[${i}]', ft)};')
			tvs << tv
			itys << ft
			spl << false
		}
		one = false
	}
	for i, kid in n.kids {
		if rvals {
			break
		}
		sp := n.c.kinds.len > 0 && n.c.kinds[i] == 'splice'
		g.hold++
		shn := g.hnode
		g.hnode = voidptr(kid)
		v, t := if n.k == .seq && !sp { g.gen_seq_item(kid) } else { g.gen(kid) }
		g.hnode = shn
		g.hold--
		if !g.ok || t.k == .never || t.errv {
			return g.fail()
		}
		mut ity := t
		if sp {
			if t.k != .arr || isnil(t.elem) || t.elem.k == .never {
				return g.fail()
			}
			ity = t.elem
		}
		if !(ity.scalar() || ity.k == .str || ity.k == .rec) || ity.errv {
			return g.fail()
		}
		if itys.len > 0 && !ty_eq(itys[0], ity) {
			one = false
		}
		tv := g.t(t)
		g.b.writeln('  ${tv} = ${v};')
		tvs << tv
		itys << ity
		spl << sp
	}
	if one {
		return g.fail()
	}
	g.fid++
	id := g.fid
	out := 'o${id}'
	capv := 'oc${id}'
	g.tdecl << '  cxa* ${out} = 0; int64_t ${capv} = 0;'
	g.b.writeln('  ${out} = cxn_arr(ctx, 0); if (!${out}) return 1; ${capv} = 0;')
	saved := g.st.clone()
	saved_loops := g.loops.clone()
	// a first pass reads each run's yield shape (undone): runs of one shape
	// collect it; runs that yield an opaque value beside scalars or strings
	// collect every yield opaque (a native one handed over as its node, an
	// 'id' host site) — a unit's second try under cx-private#2055 reads a
	// def's call through the evaluator opaque (frequency-table's grouping in
	// main-lines' int arm, beside occurrences' native string)
	sp0 := g.snap()
	neff0 := g.neff
	ncatch0 := g.ncatch
	mut yts := []&NTy{}
	for i, tv in tvs {
		yts << g.gen_seg_run(f, st.slots[0], tv, itys[i], spl[i], saved, out, capv, unsafe { nil })
		if !g.ok {
			g.st = saved.clone()
			g.loops = saved_loops
			return g.fail()
		}
	}
	g.undo(sp0)
	g.neff = neff0
	g.ncatch = ncatch0
	mut yt := yts[0]
	if yts.any(!ty_eq(it, yts[0])) {
		if !yts.all(it.k == .opq || it.scalar() || it.k == .str) || !yts.any(it.k == .opq) {
			g.st = saved.clone()
			g.loops = saved_loops
			g.why = 'for_ over a literal of mixed shapes: yields of more than one shape'
			return g.fail()
		}
		yt = nty(.opq)
	}
	for i, tv in tvs {
		g.gen_seg_run(f, st.slots[0], tv, itys[i], spl[i], saved, out, capv, yt)
		if !g.ok {
			g.st = saved.clone()
			g.loops = saved_loops
			return g.fail()
		}
	}
	g.st = saved.clone()
	g.loops = saved_loops
	if native_trace {
		native_tr('cx-native: for over a literal of mixed shapes, by runs of one shape')
	}
	return out, &NTy{
		k:     .arr
		elem:  yt
		array: f.oform == .array
		mark:  if f.oform == .array { arr_marker_name } else { '' }
	}
}

// seg_literal_one_shape: literal N is plain scalar literals of one shape (no
// [?splice], no other item) — gen_for walks it as an array, and
// gen_for_segments is not tried: its snapshot and the items read twice cost a
// built executable's generation at a def's first call (a program's top-level
// [?for [in $n (1, 1, 1, N)] …], native_par_lazy_test's N=1 peak)
fn seg_literal_one_shape(n &CN) bool {
	if n.c.kinds.any(it == 'splice') || n.kids.len == 0 {
		return false
	}
	mut first := unsafe { &NTy(nil) }
	for kid in n.kids {
		if isnil(kid) || kid.k != .lit || !kid.v.is_scalar_node() {
			return false
		}
		t := native_ty(kid.v, 0) or { return false }
		if isnil(first) {
			first = t
		} else if !ty_eq(first, t) {
			return false
		}
	}
	return true
}

// gen_seg_run is one run of gen_for_segments: the body over the plain item TV
// (or over each item of the spliced sequence TV) in SLOT with shape ITY, its
// yield pushed onto OUT — as it is when WANT is nil (the yield's shape
// answered), as an opaque value when WANT is opaque: an opaque yield only when
// it is not the empty sequence (for_yield_is_empty, as gen_for drops it), a
// native one handed over as its node ('id')
fn (mut g NGen) gen_seg_run(f &CFor, slot int, tv string, ity &NTy, spl bool, saved map[int]&NTy, out string, capv string, want &NTy) &NTy {
	g.st = saved.clone()
	g.loops = []NLoop{}
	if spl {
		k := g.t(nty(.i64_))
		g.b.writeln('  for (${k} = 0; ${k} < ${tv}->n; ${k}++) {')
		g.b.writeln(sig_poll('${k}'))
		g.write_slot(slot, ity, dec('${tv}->d[${k}]', ity))
	} else {
		g.b.writeln('  {')
		g.write_slot(slot, ity, tv)
	}
	yv, t := g.gen_held(f.yield)
	if !g.ok || t.k == .never || t.k in [.arr, .tup, .tree] || !native_no_errv_held([t])
		|| (!isnil(want) && want.k != .opq && !ty_eq(want, t)) {
		if g.why == '' {
			g.why = 'for_ over a literal of mixed shapes: its yield'
		}
		g.nok()
		return nty(.never)
	}
	if isnil(want) {
		// the first pass: the shape only, nothing collected
		g.b.writeln('  }')
		return t
	}
	if want.k == .opq && t.k == .opq {
		ev := g.t(t)
		g.b.writeln('  ${ev} = ${yv};')
		if native_yield_nonempty_literal(f.yield) {
			g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(ev, t)})) return 1;')
		} else {
			e, _ := g.gen_host_vals([ev], [t], NHost{
				kind: 'emptyyield'
				tys:  [t]
				rt:   nty(.bool_)
			})
			if !g.ok {
				return nty(.never)
			}
			c := g.t(nty(.bool_))
			g.b.writeln('  ${c} = ${e};')
			g.b.writeln('  if (!${c}) { if (cxn_push(ctx, ${out}, &${capv}, ${enc(ev, t)})) return 1; }')
		}
	} else if want.k == .opq {
		hv := g.t(t)
		g.b.writeln('  ${hv} = ${yv};')
		bv, bt := g.gen_host_vals([hv], [t], NHost{
			kind: 'id'
			tys:  [t]
			rt:   nty(.opq)
		})
		if !g.ok {
			return nty(.never)
		}
		ov := g.t(bt)
		g.b.writeln('  ${ov} = ${bv};')
		g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(ov, bt)})) return 1;')
	} else {
		g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(yv, t)})) return 1;')
	}
	g.b.writeln('  }')
	return t
}

// gen_for is the compiled [?for] / [?for-array]: generator, ($i, $x) over
// [?enumerate], [where] and [= …] clauses in source order, the yields
// collected (the least literal [take N] bounds them), shaped as the
// comprehension's outer form.
fn (mut g NGen) gen_for(f &CFor) (string, &NTy) {
	if f.yform != .sequence || f.oform == .map {
		return g.fail()
	}
	// S11b: a counted variable registered here is the loop's only while its
	// body is generated
	rf0 := g.rfor.clone()
	defer {
		g.rfor = rf0.clone()
	}
	// S11c-1: a counted loop from 0 whose carried rotation is checked once
	// before it (gen_for_hoisted); else the loop below
	if native_rotate_carry_on && voidptr(f) != g.rhq.f && voidptr(f) != g.rhz_off {
		if hq := g.rc_hoist_shape(f) {
			if hv, ht := g.gen_for_hoisted(f, hq) {
				return hv, ht
			}
		}
	}
	if f.steps.len == 3 && f.steps[1].kind == .barrier {
		sp := g.snap()
		v, t := g.gen_for_group_order(f)
		if g.ok {
			return v, t
		}
		g.undo(sp)
		g.ok = true
	}
	if gix := for_group_bind_shape(f) {
		return g.gen_for_group_bind(f, gix)
	}
	// one generator over a `(…)` / `[…]` literal whose items are of more than
	// one shape: the body generated once per run of items of one shape
	// (gen_for_segments, cx-private#2046 family D)
	if f.steps.len == 1 && f.steps[0].kind == .gen && isnil(f.steps[0].skip)
		&& isnil(f.steps[0].chunk) && !isnil(f.steps[0].expr)
		&& (f.steps[0].expr.k in [.seq, .arr] || g.map_values_src(f.steps[0].expr))
		&& f.steps[0].slots.len == 1 && f.take < 0 && f.ptake < 0 && voidptr(f) != g.sink
		&& voidptr(f) != g.rsink && !seg_literal_one_shape(f.steps[0].expr) {
		sp := g.snap()
		sv, st := g.gen_for_segments(f)
		if g.ok && st.k == .arr {
			return sv, st
		}
		g.undo(sp)
	}
	g.fid++
	id := g.fid
	// the output collection: its element shape is the yield's, known once
	// the yield is generated; the C variables are typed by the arena slots
	out := 'o${id}'
	capv := 'oc${id}'
	g.tdecl << '  cxa* ${out} = 0; int64_t ${capv} = 0;'
	apos := g.b.len
	g.b.writeln('  ${out} = cxn_arr(ctx, 0); if (!${out}) return 1; ${capv} = 0;')
	alen := g.b.len - apos
	if f.take == 0 || f.ptake == 0 {
		return g.fail()
	}
	// a prefix consumer's bound counts non-empty yields (CRun.for_step): a
	// native value is never absent, so it bounds every yield, as [take N];
	// an opaque yield may be the empty sequence, which [take N] counts and
	// the answer drops (cx-private#2049) — its yields are counted in yc
	if f.take > 0 {
		g.tdecl << '  int64_t yc${id} = 0;'
		g.b.writeln('  yc${id} = 0;')
	}
	mut bound := f.take
	if f.ptake > 0 && (bound < 0 || f.ptake < bound) {
		bound = f.ptake
	}
	// the [$sum …] this comprehension is the argument of (gen_builtin): an
	// unbounded comprehension's float or int yields fold here, in the order
	// the sum arm folds the collection (a float's += from 0, an int's checked
	// add); any other yield is collected as before and the sum arm reads it
	sink := voidptr(f) == g.sink && bound < 0
	g.sink = unsafe { nil }
	// the fused fold call this comprehension is the argument of
	// (gen_fold_fuse, cx-private#2120 S11a): each yield folds into the call's
	// accumulators (fold_step), no item kept, the round's arena released as a
	// sum's
	rsk := voidptr(f) == g.rsink && bound < 0 && !isnil(g.rfold) && !sink
	mut rfd := g.rfold
	g.rsink = unsafe { nil }
	keep := voidptr(f) == g.keepf
	g.keepf = unsafe { nil }
	// the [$first …] this comprehension is the argument of, bounded to one
	// yield: the first yield is the answer (fv), ff whether one came
	fsink := voidptr(f) == g.fsink && bound == 1 && !keep && !sink
	g.fsink = unsafe { nil }
	// the [\$count …] this comprehension is the argument of (gen_builtin), its
	// yield a slot: counted in accc where the slot's shape is native
	csink := voidptr(f) == g.csink && bound < 0 && !sink && !fsink && !isnil(f.yield)
		&& f.yield.k == .local
	g.csink = unsafe { nil }
	accc := if csink { g.t(nty(.i64_)) } else { '' }
	if csink {
		g.b.writeln('  ${accc} = 0;')
	}
	mut csunk := false
	ff := if fsink { g.t(nty(.i64_)) } else { '' }
	mut fv := ''
	if fsink {
		g.b.writeln('  ${ff} = 0;')
	}
	// a kept comprehension's counters (NKept, cx-core-code#305 piece 2)
	mut ksv := NKept{}
	nk0 := g.nkeep
	if keep {
		ksv = NKept{
			ok: true
			n:  'kn${id}'
			f:  'kf${id}'
			b:  'kb${id}'
			a:  out
		}
		g.tdecl << '  int64_t kn${id} = 0; int64_t kf${id} = -1; int64_t kb${id} = -1;'
		g.b.writeln('  kn${id} = 0; kf${id} = -1; kb${id} = -1;')
	}
	accf := if sink { g.t(nty(.f64_)) } else { '' }
	acci := if sink { g.t(nty(.i64_)) } else { '' }
	// accn: the float yields folded — the walker's sum of none is the int 0,
	// which a float answer cannot be, so an empty float fold leaves the call
	// to the compiled tree
	accn := if sink { g.t(nty(.i64_)) } else { '' }
	// acct: RULING SUM-270 (a) — the float yields add in fixed blocks of 65,536 (sum_blocks.v):
	// accf is the block's sum from 0.0, acct the finished blocks' sums added in order
	acct := if sink { g.t(nty(.f64_)) } else { '' }
	if sink {
		g.b.writeln('  ${accf} = 0; ${acci} = 0; ${accn} = 0; ${acct} = 0;')
	}
	mut sunk := false
	mapf := !isnil(g.mapfor) && voidptr(f) == g.mapfor
	for st in f.steps {
		if (!isnil(st.skip) || !isnil(st.chunk)) && st.kind != .gen && st.kind != .gen_enum {
			// [?drop N …] / [?chunks N …] under a ($a, $b) generator: the
			// compiled tree's (its count's refusals are the walker's)
			return g.fail()
		}
	}
	saved := g.st.clone()
	saved_loops := g.loops.clone()
	g.loops = []NLoop{}
	mut yt := nty(.never)
	mut close := 0
	mut ok := true
	mut yip := false
	// ysrc: a comprehension that yields in place answers the array it walks
	// (the source's variable; ypre0 .. ypre1: where its own array was sized)
	mut ysrc := ''
	mut ypre0 := -1
	mut ypre1 := -1
	mut yin := false
	// a windows generator's slot and its one header (gen_windows_head)
	mut wslot := -1
	mut whdr := ''
	// a round's garbage goes back (for_round_release) and its opaque answers
	// with it (opq_pack) when the comprehension has one generator (a nested
	// generator's source is built inside the outer round) and yields a
	// compact shape: rm<rid> is the mark taken at the first round's yield,
	// rk<rid> whether it has been (reset here, so a comprehension entered
	// again takes it again), rob the opaque list's length then
	g.fid++
	rid := g.fid
	g.tdecl << '  int64_t rm${rid}[5]; int64_t rb${rid}[4]; int rk${rid} = 0; int rx${rid} = 0; int rg${rid} = 0;'
	g.b.writeln('  rk${rid} = 0; rx${rid} = 0; rg${rid} = 0;')
	if rsk {
		// a fused fold's round keeps nothing past its end (its folds are
		// ints): no mark at turn 1 — the bump's cursor is read there (rc,
		// rq), and the mark is taken only at the end of a round that moved
		// it (fold_fuse_lazy_mark; cx-private#2120 S11a part 2)
		g.tdecl << '  uint8_t* rc${rid} = 0; int rq${rid} = 0;'
		g.b.writeln('  rq${rid} = 0;')
	}
	// where the comprehension's code starts and where its round mark was
	// written (for_round_release reads them: a round that allocates nothing
	// drops both the mark and the release measure)
	r0 := g.b.len
	mut rmp0 := -1
	mut rmp1 := -1
	// a range generator's round top (native_for_round_top_on)
	mut rtop0 := -1
	mut rtop1 := -1
	hsnap := g.hosts.len
	mut single_gen := f.steps.len >= 1
	for si, st in f.steps {
		if si > 0 && st.kind !in [.filter, .bind] {
			single_gen = false
		}
	}
	mut rrel := false
	// S11c-1's hoisted arm (rc_open answered true) and where the round's
	// rec-by-value calls start in rbv (S11c-2)
	mut rhz_arm := false
	rbv0 := g.rbv.len
	mut rpack := false
	mut rob := ''
	// rlc: the count of this loop's yields the opaque list holds (a yield answered as a sink
	// handle by its 'opackh' site holds none)
	mut rlc := ''
	// the first-match scan's marks (for_first_scan): where the one
	// generator's loop line was written and how long it is, where the round's
	// own code starts, where the filter's `if` was written, the loop's
	// source, index and the filter's value
	fscan := fsink && native_fscan_on && f.steps.len == 2 && f.steps[1].kind == .filter
	mut fs_loop := -1
	mut fs_len := 0
	mut fs_body := -1
	mut fs_if := -1
	mut fs_src := ''
	mut fs_ii := ''
	mut fs_pv := ''
	// sum-blocks-r6: the one generator's loop line of a summing round (where it was written, its
	// length, its index and its end) — gen_for writes it again strip-mined (for_sum_strip) when the
	// round's yield is a float added at most once a step
	mut sb_loop := -1
	mut sb_len := 0
	mut sb_ii := ''
	mut sb_n := ''
	mut sb_bare := false
	for si, st in f.steps {
		match st.kind {
			.gen, .gen_enum {
				if !isnil(st.skip) || !isnil(st.chunk) {
					// a generator over [?drop N S] / [?chunks N S] over a
					// collection (cx-private#1959: fasta's `wrapped` walks
					// [?chunks 60 $letters] over S[s] and the whole def was
					// refused): the items from N, or in slices of N with the
					// trailing partial slice, each slice the `(…)` sequence
					// CRun.for_step builds; a negative N or a zero chunk
					// leaves the call to the walker, whose refusal it is
					sv, ts := g.gen(st.expr)
					if !g.ok || ts.k != .arr {
						ok = false
						break
					}
					mut skv := '0'
					if !isnil(st.skip) {
						kv, kt := g.gen(st.skip)
						if !g.ok || kt.k != .i64_ {
							ok = false
							break
						}
						skv = kv
					}
					mut chv := '0'
					if !isnil(st.chunk) {
						cv, ctk := g.gen(st.chunk)
						if !g.ok || ctk.k != .i64_ {
							ok = false
							break
						}
						chv = cv
					}
					src := g.t(ts)
					ii := g.t(nty(.i64_))
					sk := g.t(nty(.i64_))
					cs := g.t(nty(.i64_))
					ix := g.t(nty(.i64_))
					g.b.writeln('  ${src} = ${sv}; ${sk} = ${skv}; ${cs} = ${chv}; ${ix} = 0;')
					g.b.writeln('  if (${sk} < 0) return 1;')
					if isnil(st.chunk) {
						g.b.writeln('  for (${ii} = ${sk}; ${ii} < ${src}->n; ${ii}++) {')
						g.b.writeln(sig_poll('${ii}'))
						close++
						g.b.writeln('  ${ix}++;')
						if st.kind == .gen {
							g.write_slot(st.slots[0], ts.elem, dec('${src}->d[${ii}]', ts.elem))
						} else {
							g.write_slot(st.slots[0], nty(.i64_), ix)
							g.write_slot(st.slots[1], ts.elem, dec('${src}->d[${ii}]', ts.elem))
						}
						continue
					}
					ct := &NTy{
						k:     .arr
						elem:  ts.elem
						array: false
						mark:  seq_marker_name
					}
					ch := g.t(ct)
					ln := g.t(nty(.i64_))
					g.b.writeln('  if (${cs} <= 0) return 1;')
					g.b.writeln('  for (${ii} = ${sk}; ${ii} < ${src}->n; ${ii} += ${cs}) {')
					g.b.writeln(sig_poll('${ii}'))
					close++
					g.b.writeln('  ${ln} = ${src}->n - ${ii}; if (${ln} > ${cs}) ${ln} = ${cs};')
					g.b.writeln('  ${ch} = cxn_arr(ctx, ${ln}); if (!${ch}) return 1;')
					g.b.writeln('  memcpy(${ch}->d, ${src}->d + ${ii}, 8 * (size_t)${ln}); ${ch}->n = ${ln};')
					g.b.writeln('  ${ix}++;')
					if st.kind == .gen {
						g.write_slot(st.slots[0], ct, ch)
					} else {
						g.write_slot(st.slots[0], nty(.i64_), ix)
						g.write_slot(st.slots[1], ct, ch)
					}
					continue
				}
				// [$str:windows S K] (cx-private#2046, family A: k-nucleotide's
				// occurrences, [?for [in $m [$str:windows $dna K]] [where [= $m $s]]
				// [yield $m]]): walked in place (gen_windows_head), the window one
				// header rewritten each step — only when nothing after the
				// generator can keep it (windows_gen_keeps_none); a yielded window
				// is copied at the yield
				if st.kind == .gen && g.str_windows_call(st.expr) {
					if wslot >= 0 || !windows_gen_keeps_none(f, si, st.slots[0]) {
						if g.why == '' {
							g.why = 'for_ over str:windows: a window kept past its step'
						}
						ok = false
						break
					}
					hdr := 'wh${id}'
					g.tdecl << '  cxs ${hdr};'
					wix := g.gen_windows_head(st.expr, hdr) or {
						ok = false
						break
					}
					_ = wix
					close++
					g.write_slot(st.slots[0], nty(.str), '(&${hdr})')
					wslot = st.slots[0]
					whdr = hdr
					continue
				}
				// $range LO HI over ints, or a collection
				if st.expr.k == .call_b && st.expr.name == 'range' && st.expr.kids.len == 2
					&& !(n_shadowed(g.ds, 'range')) {
					g.host_name('range')
					if !g.ok {
						ok = false
						break
					}
					lo, tl := g.gen(st.expr.kids[0])
					hi, th := g.gen(st.expr.kids[1])
					if !g.ok || tl.k != .i64_ || th.k != .i64_ {
						ok = false
						break
					}
					iv := g.t(nty(.i64_))
					hv := g.t(nty(.i64_))
					ix := g.t(nty(.i64_))
					g.b.writeln('  ${hv} = ${hi}; ${ix} = 0;')
					mut rch := false
					if st.kind == .gen {
						// S11b: a rotation by the variable carried across the turns
						rch = g.rc_open(f, si, st.slots[0], 'rcf${id}')
						rhz_arm = rhz_arm || rch
					}
					if native_for_counted_on && si == 0 && !sink && !rsk && !fsink && !csink {
						// the output sized to the range's count (the bound when a
						// [take N] or a prefix consumer cuts it shorter), as one
						// over a collection is sized to it (native_for_counted_on)
						mut pc := ''
						if bound > 0 {
							pc = ' if (pc_ > ${bound}) pc_ = ${bound};'
						}
						g.b.writeln('  { int64_t pl_ = ${lo}; if (${hv} >= pl_ && (uint64_t)${hv} - (uint64_t)pl_ < ${native_for_counted_max}) { int64_t pc_ = (int64_t)((uint64_t)${hv} - (uint64_t)pl_) + 1;${pc} ${out}->d = (uint64_t*)cxn_alloc(ctx, 8 * pc_); if (!${out}->d) return 1; ${capv} = pc_; } }')
					}
					g.b.writeln('  for (${iv} = ${lo}; ${iv} <= ${hv}; ${iv}++) {')
					g.b.writeln(sig_poll('${iv}'))
					close++
					if native_for_round_top_on && si == 0 && rtop0 < 0 {
						// where the round mark goes when the rounds release
						// (for_round_top): a line of spaces until then
						rtop0 = g.b.len
						g.b.writeln(' '.repeat(native_round_top_room))
						rtop1 = g.b.len
					}
					if st.kind == .gen {
						g.write_slot(st.slots[0], nty(.i64_), iv)
					} else {
						g.b.writeln('  ${ix}++;')
						g.write_slot(st.slots[0], nty(.i64_), ix)
						g.write_slot(st.slots[1], nty(.i64_), iv)
					}
					// the loop variable must not overflow past INT64_MAX
					g.b.writeln('  if (${iv} == 9223372036854775807LL) return 1;')
					if rch {
						g.rc_turn(st.slots[0], iv)
					}
					continue
				}
				// $range LO HI STEP over ints (cx-private#2046, item F): the
				// walker's inclusive strided walk — down for a negative step,
				// nothing when the direction disagrees; a zero step leaves for
				// the walker (its CXER0100), as does a step that would carry the
				// loop variable past int64's ends
				if st.expr.k == .call_b && st.expr.name == 'range' && st.expr.kids.len == 3
					&& !(n_shadowed(g.ds, 'range')) {
					g.host_name('range')
					if !g.ok {
						ok = false
						break
					}
					rlo, rtl := g.gen(st.expr.kids[0])
					rhi, rth := g.gen(st.expr.kids[1])
					rsp, rtsp := g.gen(st.expr.kids[2])
					if !g.ok || rtl.k != .i64_ || rth.k != .i64_ || rtsp.k != .i64_ {
						ok = false
						break
					}
					riv := g.t(nty(.i64_))
					rhv := g.t(nty(.i64_))
					rsv := g.t(nty(.i64_))
					rix := g.t(nty(.i64_))
					g.b.writeln('  ${riv} = ${rlo}; ${rhv} = ${rhi}; ${rsv} = ${rsp}; ${rix} = 0;')
					g.b.writeln('  if (${rsv} == 0) return 1;')
					g.b.writeln('  for (; ${rsv} > 0 ? ${riv} <= ${rhv} : ${riv} >= ${rhv}; ${riv} += ${rsv}) {')
					g.b.writeln(sig_poll('${riv}'))
					close++
					if st.kind == .gen {
						g.write_slot(st.slots[0], nty(.i64_), riv)
					} else {
						g.b.writeln('  ${rix}++;')
						g.write_slot(st.slots[0], nty(.i64_), rix)
						g.write_slot(st.slots[1], nty(.i64_), riv)
					}
					// the step must not carry the loop variable past int64's ends
					g.b.writeln('  if (${rsv} > 0 ? ${riv} > 9223372036854775807LL - ${rsv} : ${riv} < (-9223372036854775807LL - 1) - ${rsv}) return 1;')
					continue
				}
				g.rip_done = unsafe { nil }
				mut sv, mut ts := g.gen(st.expr)
				if g.ok && ts.k == .opq && !ts.errv && ts.osrc == 'csvrows' && st.kind == .gen
					&& st.slots.len == 1 && !mapf {
					// a generator over the rows [$csv:rows HANDLE] answered
					// (cx-core-code#270, the cx pivots kernels' load): the
					// walker's own iteration through an 'onext' host site per
					// item — the item read as iter_source_read reads it (the
					// stream pulled one on, a single-use stream keeping only
					// the item read), kept in the opaque list and read by its
					// index; -1 ends the loop. The item is a row of strings
					// (NTy.osrc 'csvrow'): its member reads answer native
					// strings. The round's pack (rpack) drops the row once
					// its yield is pushed
					osv := g.t(ts)
					oi := g.t(nty(.i64_))
					g.b.writeln('  ${osv} = ${sv}; ${oi} = 0;')
					g.b.writeln('  for (;; ${oi}++) {')
					g.b.writeln('  if (*ctx->sig) return 1;')
					close++
					nx, _ := g.gen_host_vals([osv, oi], [ts, nty(.i64_)], NHost{
						kind: 'onext'
						tys:  [ts, nty(.i64_)]
						rt:   nty(.i64_)
					})
					if !g.ok {
						ok = false
						break
					}
					g.b.writeln('  if (${nx} < 0) break;')
					g.write_slot(st.slots[0], &NTy{
						k:    .opq
						osrc: 'csvrow'
					}, '((uint64_t)(${nx}))')
					continue
				}
				if g.ok && ts.k == .tup && f.olist && si == 0 {
					// a record's values read in the shape the training run
					// noted for the call (a tuple of a row's mixed cells:
					// map:values goes through the evaluator, its answer read
					// in its noted shape) — read opaque ('id' site) and
					// walked as below
					tv := g.t(ts)
					g.b.writeln('  ${tv} = ${sv};')
					sv, ts = g.gen_host_vals([tv], [ts], NHost{
						kind: 'id'
						tys:  [ts]
						rt:   nty(.opq)
					})
				}
				if g.ok && ts.k == .opq && (!ts.errv || ts.merr) && f.olist && (si == 0 || (si == 1 && f.oflat)) {
					// an opaque collection (a comprehension's answer the
					// columnar engine made, the cx pivots queries' row
					// printer over it: cx-private#2047) is walked as the
					// sequence of its items, each opaque: the 'oseq' site
					// answers a list's items (an iterator not yet read
					// through, or any other value, leaves the run)
					// — a source that may be an err (NTy.merr: a record's
					// [$map:values] in the printer's held yield) is narrowed
					// first by gen_host_vals: an err ends the run with it
					// (errors case (ii)), as at a call
					ov := g.t(ts)
					g.b.writeln('  ${ov} = ${sv};')
					sv, ts = g.gen_host_vals([ov], [ts], NHost{
						kind: 'oseq'
						tys:  [ts]
						rt:   &NTy{
							k:     .arr
							elem:  nty(.opq)
							array: false
						}
					})
				}
				if !g.ok || ts.k != .arr {
					if native_trace {
						native_tr('cx-native: for_ generator ${si} refused: source ${if isnil(ts) { '?' } else { ts.key() }} (ok ${g.ok}, olist ${f.olist}, merr ${!isnil(ts) && ts.merr}, why ${g.why})')
					}
					if g.ok && g.why == '' {
						g.why = 'for_ over ${ts.key()}'
					}
					ok = false
					break
				}
				// yields in place: the one generator walks the answer of a fold
				// that wrote its records in place, and the yield is a record
				// literal reading the item by member only
				if f.steps.len == 1 && st.kind == .gen && bound < 0 && st.expr.k == .reduce
					&& !isnil(g.rip_done) && g.rip_done == voidptr(st.expr) && ts.elem.k == .rec
					&& f.yield.k == .map_ && cn_member_only(f.yield, st.slots[0]) {
					yip = true
				}
				src := g.t(ts)
				ii := g.t(nty(.i64_))
				g.b.writeln('  ${src} = ${sv};')
				if si == 0 && !sink {
					// the output sized to the first generator's array (the bound
					// when a [take N] or a prefix consumer cuts it shorter):
					// cxn_push grew it by doubling from 8 and copied it each
					// time (n-body's step: a 5-item array, three allocations
					// and two copies a step); a filter yields fewer and leaves
					// the rest of the slots unused, at most the source's size
					mut pc := 'int64_t pc_ = ${src}->n;'
					if bound > 0 {
						pc += ' if (pc_ > ${bound}) pc_ = ${bound};'
					}
					pre0 := g.b.len
					g.b.writeln('  if (${src}->n > 0) { ${pc} ${out}->d = (uint64_t*)cxn_alloc(ctx, 8 * pc_); if (!${out}->d) return 1; ${capv} = pc_; }')
					if yip && !keep {
						ysrc = src
						ypre0 = pre0
						ypre1 = g.b.len
					}
				}
				if fscan && si == 0 {
					fs_loop = g.b.len
				}
				if sink && si == 0 {
					sb_loop = g.b.len
				}
				g.b.writeln('  for (${ii} = 0; ${ii} < ${src}->n; ${ii}++) {')
				if fscan && si == 0 {
					fs_len = g.b.len - fs_loop
				}
				if sink && si == 0 {
					sb_len = g.b.len - sb_loop
					sb_ii = ii
					sb_n = '${src}->n'
				}
				g.b.writeln(sig_poll('${ii}'))
				if fscan && si == 0 {
					fs_body = g.b.len
					fs_src = src
					fs_ii = ii
				}
				close++
				if st.kind == .gen {
					g.write_slot(st.slots[0], ts.elem, dec('${src}->d[${ii}]', ts.elem))
				} else {
					g.write_slot(st.slots[0], nty(.i64_), '(${ii} + 1)')
					g.write_slot(st.slots[1], ts.elem, dec('${src}->d[${ii}]', ts.elem))
				}
			}
			.gen_pair {
				// ($a, $b) over [?zip X Y] of two native sequences
				// (cx-private#2046 item E: spectral-norm's dot): the walker's
				// n-ary stepper stops at the shorter, each pair X's item and
				// Y's — read in place, no pair built. Any other source of
				// the zip leaves the call to the compiled tree.
				if st.expr.k == .iter_ && st.expr.name == 'zip' && st.expr.kids.len == 2 {
					xv, tx := g.gen(st.expr.kids[0])
					if !g.ok {
						ok = false
						break
					}
					yv, ty := g.gen(st.expr.kids[1])
					if !g.ok {
						ok = false
						break
					}
					if tx.k != .arr || ty.k != .arr || isnil(tx.elem) || isnil(ty.elem)
						|| tx.elem.k == .never || ty.elem.k == .never {
						if g.why == '' {
							g.why = 'for_ over zip of ${tx.key()} and ${ty.key()}'
						}
						ok = false
						break
					}
					xs := g.t(tx)
					ys := g.t(ty)
					zn := g.t(nty(.i64_))
					ii := g.t(nty(.i64_))
					g.b.writeln('  ${xs} = ${xv}; ${ys} = ${yv}; ${zn} = ${xs}->n < ${ys}->n ? ${xs}->n : ${ys}->n;')
					if sink && si == 0 {
						sb_loop = g.b.len
					}
					g.b.writeln('  for (${ii} = 0; ${ii} < ${zn}; ${ii}++) {')
					if sink && si == 0 {
						sb_len = g.b.len - sb_loop
						sb_ii = ii
						sb_n = zn
					}
					g.b.writeln(sig_poll('${ii}'))
					close++
					g.write_slot(st.slots[0], tx.elem, dec('${xs}->d[${ii}]', tx.elem))
					g.write_slot(st.slots[1], ty.elem, dec('${ys}->d[${ii}]', ty.elem))
					continue
				}
				// ($a, $b) over a collection of two-item tuples: each item's
				// two values (CRun.for_step's plain two-item sequence)
				sv, ts := g.gen(st.expr)
				if !g.ok || ts.k != .arr || ts.elem.k != .tup || ts.elem.fts.len != 2 {
					ok = false
					break
				}
				src := g.t(ts)
				ii := g.t(nty(.i64_))
				pt := g.t(ts.elem)
				g.b.writeln('  ${src} = ${sv};')
				if fscan && si == 0 {
					fs_loop = g.b.len
				}
				if sink && si == 0 {
					sb_loop = g.b.len
				}
				g.b.writeln('  for (${ii} = 0; ${ii} < ${src}->n; ${ii}++) {')
				if fscan && si == 0 {
					fs_len = g.b.len - fs_loop
				}
				if sink && si == 0 {
					sb_len = g.b.len - sb_loop
					sb_ii = ii
					sb_n = '${src}->n'
				}
				g.b.writeln(sig_poll('${ii}'))
				if fscan && si == 0 {
					fs_body = g.b.len
					fs_src = src
					fs_ii = ii
				}
				close++
				g.b.writeln('  ${pt} = ${dec('${src}->d[${ii}]', ts.elem)};')
				g.write_slot(st.slots[0], ts.elem.fts[0], dec('${pt}[0]', ts.elem.fts[0]))
				g.write_slot(st.slots[1], ts.elem.fts[1], dec('${pt}[1]', ts.elem.fts[1]))
			}
			.filter {
				pv, pt := g.gen(st.expr)
				if !g.ok || pt.k != .bool_ {
					ok = false
					break
				}
				if fscan && si == 1 && fs_body >= 0 {
					fs_if = g.b.len
					fs_pv = pv
				}
				g.b.writeln('  if (${pv}) {')
				close++
			}
			.bind {
				// a bound err is the walker's binding, held (yielded later or not
				// read): NGen.hold
				bv, bt := g.gen_held(st.expr)
				if !g.ok || bt.k == .never {
					ok = false
					break
				}
				g.write_slot(st.slots[0], bt, bv)
			}
			.take_while, .drop_while, .barrier {
				// the compiled tree's (cx-private#1965); not in the native subset yet
				if st.kind == .barrier && g.why == '' {
					g.why = 'for_ with an [order-by] / [group-by]'
				}
				ok = false
				break
			}
		}
	}
	if ok && g.ok && yip {
		// the item's record (the generator's slot) takes the yield's members,
		// each read before any is written
		ity := g.sty(f.steps[0].slots[0]) or { nty(.never) }
		g.hold++
		yv, t := g.gen_rip_yield(f.yield, g.read_slot(f.steps[0].slots[0], ity), ity, f.steps[0].slots[0])
		g.hold--
		if !g.ok || t.k != .rec {
			ok = false
		} else {
			yt = t
			if native_rip_same_on && g.rip_inplace && ysrc != '' && ypre0 >= 0 && ypre1 > ypre0
				&& ypre1 <= g.b.len {
				// every item's record is written where it is and none is left
				// out: the answer holds the source's items in the source's
				// order, so it IS the source's items — no array of its own, no
				// push (https://github.com/cx-home/cx-private/issues/2052:
				// n-body's advance built a 5-item array a step beside the one
				// its fold had just written). The fold's array has no other
				// holder (the proof the in-place yield stands on); the sizing
				// of the answer's own array is blanked
				yin = true
				unsafe {
					mut bp := &u8(g.b.data)
					for bi in ypre0 .. ypre1 {
						if bp[bi] != `\n` {
							bp[bi] = ` `
						}
					}
				}
				g.b.writeln('  /* cxn for answers its source */')
			} else {
				g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(yv, yt)})) return 1;')
			}
			if native_trace {
				native_tr('cx-native: for yields in place')
			}
		}
	} else if ok && g.ok && csink && g.count_sink_yield(f.yield) {
		// a counted yield of a slot's native value: one more, nothing kept
		g.b.writeln('  ${accc}++;')
		sunk = true
		csunk = true
	} else if ok && g.ok {
		// cx-private#2049: the literal `()` yields nothing, and an opaque
		// yield is pushed only when it is not the empty sequence
		// (for_yield_is_empty, the compiled tree's for_step drops it)
		empty_lit := native_yield_empty_literal(f.yield)
		mut yv := '0'
		mut t := nty(.opq)
		if wslot >= 0 && f.yield.k == .local && f.yield.slot == wslot {
			// the yielded window: a header of its own over the same bytes
			wc := g.t(nty(.str))
			g.b.writeln('  ${wc} = (cxs*)cxn_alloc(ctx, 16); if (!${wc}) return 1; *${wc} = ${whdr};')
			g.write_slot(wslot, nty(.str), wc)
		}
		if !empty_lit {
			// a yield the fold sinks ([$sum [?for … [yield E]]]) is the fold's
			// step, no item kept: an err there ends the run as the walker's sum
			// over it answers it (errors case (ii); native_effects_eff_test's
			// [$sum [?for … [yield [$step $i 'r']]]])
			if rsk {
				// a self call's flat record answer the folds read by member
				// only goes to this frame's stack words, not a bump box
				// (rec_value_call's rvstack, as a [?let] name read by member)
				rvs0 := g.rvstack
				if native_rec_value_on && f.yield.k == .call_d && rfd.ys.len > 0 {
					mut mo := true
					for qi, qy in rfd.ys {
						if !cn_member_only(qy, rfd.tslot[qi]) {
							mo = false
						}
					}
					if mo {
						g.rvstack = voidptr(f.yield)
					}
				}
				yv, t = g.gen(f.yield)
				g.rvstack = rvs0
			} else if sink {
				yv, t = g.gen(f.yield)
			} else {
				skeep := g.keepn
				skst := g.kst
				mut sspine := g.kspine.move()
				sseff, sskip := g.kseff, g.kskip
				g.keepn = unsafe { nil }
				g.kst = NKept{}
				g.kspine = map[voidptr]bool{}
				g.kseff = false
				g.kskip = ''
				if keep {
					g.keepn = voidptr(f.yield)
					g.kst = ksv
					// piece 3: the yield's spine, its keep sites below it
					// jump past the yield (NGen.kspine)
					sp, ne := g.keep_spine(f.yield)
					if ne <= 1 && sp.len > 1 {
						g.kspine = sp.clone()
						g.kseff = ne == 1
						g.kskip = 'ky${id}'
					}
				}
				nsk := g.nkskip
				yv, t = g.gen_held(f.yield)
				if g.ok && g.nkskip > nsk {
					if t.k in [.i64_, .f64_, .bool_] {
						// a skipped yield is the zero value; the item stands for the kept err
						tv := g.t(t)
						g.b.writeln('  ${tv} = ${yv};')
						g.b.writeln('  if (0) { ${g.kskip}: ${tv} = 0; }')
						yv = tv
					} else {
						g.why = 'a kept err below a yield of shape ${t.k}'
						g.fail()
					}
				}
				g.keepn = skeep
				g.kst = skst
				g.kspine = sspine.move()
				g.kseff, g.kskip = sseff, sskip
			}
		}
		fyield := fsink && g.ok && t.k != .never && !empty_lit && !ty_has_opq(t)
			&& !(t.k == .arr && !mapf) && t.k != .tup && native_no_errv_held([t])
		// a map run as a loop (mapf) whose items are scalars or opaque host
		// answers (an index into the host list, no arena word) releases its
		// rounds as a comprehension does: mandelbrot's [par] map of rows (a
		// row's packed array and its copies, ~32 KB a row at 16,000) ran as
		// the serial native loop and kept a 64-row block's every row — 32
		// arena chunks at its peak, 2.21 of Go's (cx-private#2052)
		mapr := mapf && t.k in [.opq, .i64_, .f64_, .bool_]
		if g.ok && t.k != .never && single_gen && (!mapf || mapr) && wslot < 0 && !empty_lit
			&& !fyield && (!ty_has_opq(t) || native_opq_packable(t)) {
			// the arena goes back when the yield's shape is one the round's
			// end copies past the release; the opaque list is packed when the
			// round made host calls — the yield's own opaque values put again,
			// or none when it carries none (reverse-complement's main yields
			// a native join of six host answers a sequence)
			rrel = sink || rsk || native_ty_compact(t)
			rpack = !sink && !rsk && g.hosts.len > hsnap
			rmp0 = g.b.len
			if rsk {
				g.b.writeln('  if (!rq${rid}) { rc${rid} = ((cxn_bump*)ctx->arena)->cur; rq${rid} = 1; /* cxn fold fuse: no round mark */')
			} else {
				g.b.writeln(native_round_mark_c(rid))
			}
			if rpack {
				rob, _ = g.gen_host_vals([], [], NHost{
					kind: 'olen'
					rt:   nty(.i64_)
				})
				if !g.ok {
					ok = false
				}
				rlc = g.t(nty(.i64_))
				g.b.writeln('  ${rlc} = 0;')
			}
			g.b.writeln('  }')
			rmp1 = g.b.len
		}
		// a map's item that is an array is pushed as it is (no sequence
		// flattening applies to an array: the compiled tree's for_step pushes
		// it whole); so is a `(…)` literal of one or more native values of
		// one shape (cx-private#2048 piece 3: arm-cx.cx's load yields each
		// part's (hits, ns)) — a native value is never absent, so the
		// sequence is never the empty yield the answer drops, and for_step
		// pushes it whole as one item. Only a plain sequence comprehension's
		// own yield: a map run as a loop (mapf) with a pair body stays the
		// compiled tree's (native_map_loop_test), as does an array answer;
		// any other yielded collection keeps the walker's shaping
		pair := !mapf && f.oform == .sequence && !empty_lit && f.yield.k == .seq
			&& f.yield.c.kinds.len == 0 && f.yield.kids.len > 0 && t.k == .arr && !t.array
			&& t.mark == seq_marker_name
		if !g.ok || t.k == .never || (t.k == .arr && !(mapf && t.array) && !pair) || t.k == .tup
			|| !native_no_errv_held([t]) {
			// a yielded collection is shaped by the walker's flattening
			ok = false
		} else if rsk && (empty_lit || t.k == .opq || ty_has_opq(t)) {
			// a fused fold reads native fields only
			ok = false
		} else if empty_lit || (t.k == .opq && !native_yield_nonempty_literal(f.yield)) {
			yt = t
			mut c := ''
			if !empty_lit {
				ev := g.t(t)
				g.b.writeln('  ${ev} = ${yv};')
				e, _ := g.gen_host_vals([ev], [t], NHost{
					kind: 'emptyyield'
					tys:  [t]
					rt:   nty(.bool_)
				})
				if g.ok {
					c = g.t(nty(.bool_))
					g.b.writeln('  ${c} = ${e};')
					g.b.writeln('  if (!${c}) {')
					g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(ev, t)})) return 1;')
					if rpack {
						// the round's opaque answers go: the yields so far sit
						// at rob, rob + 1, … and the one just pushed is put
						// again after them
						// — the yield's word is the host's ANSWER ('opackh': the index it was
						// put at, or its sink row's handle with nothing put: P7 list cut (a),
						// https://github.com/cx-home/cx-private/issues/2119), so the yields
						// the list holds are counted here, not read off the output's length
						g.opq_pack_held('${rob} + ${rlc}', '${out}->d[${out}->n - 1]', rlc)
					}
					if f.ptake > 0 {
						g.b.writeln('  if (${out}->n >= ${f.ptake}) goto F${id}_done;')
					}
					g.b.writeln('  }')
					if rpack {
						g.b.writeln('  else {')
						g.opq_pack('${rob} + ${rlc}', [])
						g.b.writeln('  }')
					}
				} else {
					ok = false
				}
			}
			if f.take > 0 {
				g.b.writeln('  if (++yc${id} >= ${f.take}) goto F${id}_done;')
			}
		} else {
			yt = t
			if rsk {
				g.fold_step(rfd, yv, yt)
				sunk = true
				// no item is pushed: the comprehension's own array is the
				// shared empty one (as fsink's), its line written again in place
				mut repl := '  ${out} = &cxn_empty_tree; ${capv} = 0;'
				if alen > repl.len && apos + alen <= g.b.len {
					repl += ' '.repeat(alen - 1 - repl.len) + '\n'
					unsafe { vmemcpy(&u8(g.b.data) + apos, repl.str, alen) }
				}
			} else if sink && yt.k == .f64_ {
				if single_gen && sb_loop >= 0 && sb_len > 0 && !g.lcr_from(sb_loop) {
					// at most one yield a step: the block's end is the strip-mined loop's
					// (for_sum_strip), off the per-yield path
					g.b.writeln(nsink_f64_add_bare(accf, accn, yv))
					sb_bare = true
				} else {
					g.b.writeln(nsink_f64_add(accf, acct, accn, yv))
				}
				sunk = true
				g.for_no_list(out, capv, apos, alen)
			} else if sink && yt.k == .i64_ {
				g.b.writeln('  if (cxn_add_ovf(${acci}, (int64_t)(${yv}), &${acci})) return 1;')
				sunk = true
				g.for_no_list(out, capv, apos, alen)
			} else if fyield {
				fv = g.t(yt)
				g.b.writeln('  ${fv} = ${yv}; ${ff} = 1; goto F${id}_done;')
				sunk = true
				if fs_loop >= 0 && fs_body > fs_loop && fs_if >= fs_body {
					g.for_first_scan(fs_loop, fs_len, fs_body, fs_if, fs_src, fs_ii, fs_pv)
				}
				// the one yield is the answer and nothing is pushed: the
				// comprehension's own array is the shared empty one, not an
				// arena block a run (cx-private#2052: fasta's letter draw,
				// [$first [?for … [where …] [take 1] [yield $letter]]], made
				// one for each of its 200,000,000 letters). The line that
				// allocated it is written again in place, to its own length
				mut repl := '  ${out} = &cxn_empty_tree; ${capv} = 0;'
				if alen > repl.len && apos + alen <= g.b.len {
					repl += ' '.repeat(alen - 1 - repl.len) + '\n'
					unsafe { vmemcpy(&u8(g.b.data) + apos, repl.str, alen) }
				}
			} else {
				g.b.writeln('  if (cxn_push(ctx, ${out}, &${capv}, ${enc(yv, yt)})) return 1;')
				if rpack {
					// the round's opaque answers go: each yield so far holds
					// its K opaque words at rob + K * i …, the one just pushed
					// is put again after them
					slots := native_opq_slots('${out}->d[${out}->n - 1]', yt)
					g.opq_pack('${rob} + ${slots.len} * (${out}->n - 1)', slots)
				}
			}
			if bound > 0 {
				g.b.writeln('  if (${out}->n >= ${bound}) goto F${id}_done;')
			}
		}
	}
	if rrel && ok && g.ok && !(!rpack && g.for_drop_mark(r0, rmp0, rmp1))
		&& !(rsk && rhz_arm && native_fold_fuse_on && g.rbv_drop_mark(r0, rmp0, rmp1, rbv0)) {
		if rsk {
			// fold_fuse_lazy_mark: the round moved the bump (the join
			// fallback allocated, a callee's garbage stayed): the mark now, so
			// the rounds after it release as a sum's — the carried path,
			// allocating nothing, never takes one
			g.b.writeln('  if (!rk${rid} && rq${rid} && ((cxn_bump*)ctx->arena)->cur != rc${rid}) { /* cxn fold fuse: lazy mark */ ctx->mark(ctx->arena, rm${rid}); rm${rid}[4] = -1; rk${rid} = 1; rb${rid}[0] = rm${rid}[1]; rb${rid}[1] = rm${rid}[2]; rb${rid}[2] = ${native_round_step_c()}; rb${rid}[3] = rm${rid}[3]; }')
		}
		if !sink && !rsk && rtop0 >= r0 {
			g.for_round_top(rid, rtop0, rtop1, rmp0)
		}
		g.for_round_release(rid, out, capv, yt, sink || rsk)
	}
	for _ in 0 .. close {
		g.b.write_string('  }')
	}
	g.b.writeln('')
	if sb_bare && ok && g.ok {
		g.for_sum_strip(sb_loop, sb_len, sb_ii, sb_n, accf, acct, accn)
	}
	g.b.writeln('  F${id}_done: ;')
	if yin && ok && g.ok {
		g.b.writeln('  ${out}->d = ${ysrc}->d; ${out}->n = ${ysrc}->n; ${capv} = ${ysrc}->n;')
	}
	if rrel && !sink && !rsk && ok && g.ok {
		g.for_end_fit(rid, out, capv, yt)
	}
	g.st = saved.clone()
	g.loops = saved_loops
	if !ok || !g.ok {
		return g.fail()
	}
	if sunk && fv != '' {
		g.sunk = true
		if native_trace {
			native_tr("cx-native: first takes its comprehension's first yield")
		}
		g.b.writeln('  if (!${ff}) return 1;')
		return fv, yt
	}
	if sunk && rsk {
		rfd.done = true
		if native_trace {
			native_tr('cx-native: a fold call folds its comprehension, no item kept')
		}
		return '0', nty(.i64_)
	}
	if sunk && csunk {
		g.sunk = true
		if native_trace {
			native_tr('cx-native: count counts its comprehension, no item kept')
		}
		return accc, nty(.i64_)
	}
	if sunk {
		g.sunk = true
		if native_trace {
			native_tr('cx-native: sum folds its comprehension')
		}
		mut acc := acci
		if yt.k == .f64_ {
			g.b.writeln('  if (${accn} == 0) return 1;')
			g.b.writeln('  ${accf} = ${acct} + ${accf};')
			acc = accf
		}
		return acc, yt
	}
	if keep && g.nkeep > nk0 {
		g.kept = ksv
	}
	return out, &NTy{
		k:     .arr
		elem:  yt
		array: f.oform == .array
		mark:  if f.oform == .array { arr_marker_name } else { '' }
	}
}

// native_yield_empty_literal: a [?for]'s yield Y is the literal `()`, the
// empty sequence the answer drops (cx-private#2049)
fn native_yield_empty_literal(y &CN) bool {
	if isnil(y) {
		return false
	}
	if y.k == .seq {
		return y.kids.len == 0 && y.c.kinds.len == 0
	}
	return y.k == .lit && for_yield_is_empty(y.v)
}

// native_yield_nonempty_literal: Y is a `(…)` literal one of whose items is a
// scalar literal, so it is never the empty sequence (an absent item adds
// nothing, a scalar is never absent), or any other literal than `()`
fn native_yield_nonempty_literal(y &CN) bool {
	if isnil(y) {
		return false
	}
	if y.k == .seq {
		return y.c.kinds.len == 0 && y.kids.any(it.k == .lit && it.v.is_scalar_node())
	}
	return y.k == .lit && !for_yield_is_empty(y.v)
}

// native_built_array is the shape of an array the array verbs build
// (arr_native_rebuild's element).
fn native_built_array(elem &NTy) &NTy {
	return &NTy{
		k:     .arr
		elem:  elem
		array: true
		mark:  arr_marker_name
	}
}

// native_ty_compact: a loop name's shape [continue] can copy past the
// release of its loop's step — scalars, opaque nodes (not in the arena), and
// records, tuples and arrays of them; a string or a tree is not copied (its
// loop keeps every step's allocations, as before).
fn native_ty_compact(t &NTy) bool {
	return match t.k {
		.i64_, .f64_, .bool_, .opq, .str {
			// a string's bytes are copied with its header (cx-private#2052:
			// pi-digits' loop grew its digits string a round at a time and
			// kept every round's; regex-redux's fold held five whole
			// substitutions, each a host answer the arena only pointed at)
			true
		}
		.rec, .tup {
			t.fts.all(native_ty_compact(it))
		}
		.arr {
			native_ty_compact(t.elem)
		}
		else {
			false
		}
	}
}

// native_compact_words_max: the copy a [continue] makes on the C stack, in
// 8-byte words; a larger one keeps the step's allocations instead
const native_compact_words_max = 16384

// native_compact_bytes: the step garbage a loop lets gather in its arena
// chunk before a [continue] gives it back — half a chunk, so the compaction
// (two copies of every loop value) runs once per many steps, not every step
// (n-body: about 2.5 KB a step, so once in about 13 steps), and the steps in
// between bump through memory still in the cache
const native_compact_bytes = native_chunk / 2

// native_worker_step: that measure in the arena of a [par] loop's worker
// (NArena.step). Half a chunk is one arena's measure on one thread; every
// worker of a [par] loop bumped through as much of its own chunk, so the
// pages written grew with the workers (fannkuch-redux 12: twelve workers,
// two pages each where one holds the work — 384 KB of its peak,
// https://github.com/cx-home/cx-private/issues/2052). A worker's loop gives
// its steps back after 2 KB of them, and after four times the loop values'
// own size where that is more (loop_compact: the two copies of the values
// stay a fraction of what the steps allocate), never past half a chunk.
const native_worker_step = i64(2048)

// native_par_item_step_on (https://github.com/cx-home/cx-private/issues/2119,
// the 16,000 peak split): a comprehension's rounds give back at their arena's
// step (NArena.step, as a [?loop]'s steps do), not at a constant
// native_compact_bytes, and the arena of a [par] worker whose share makes host
// calls (native_par_part_hc) takes native_worker_step like the worker's with
// none. Every worker of a [par] call is live while the call's last items run,
// and each held what its item round let gather: a map of 2,000-byte packed
// rows on 18 kept threads held two 64 KB chunks a worker, 92-94 KB resident,
// 1.7 MB of the call's peak (box-p split-e1.rc). A round whose collection is NW
// words waits for four times its bytes of garbage before the next give-back
// (as loop_compact; never past native_compact_bytes), so the two copies of
// the collection stay a fraction of what the rounds allocate. Outside a [par]
// worker the step is native_compact_bytes: nothing changes there.
// CX_NATIVE_PAR_ITEM_STEP=0 is the arm before (read where the code is
// generated and where the worker's arena is made).
const native_par_item_step_on = os.getenv('CX_NATIVE_PAR_ITEM_STEP') != '0'

// native_round_step_c: the C expression of a comprehension round's give-back
// measure at its mark
fn native_round_step_c() string {
	return if native_par_item_step_on {
		'((cxn_bump*)ctx->arena)->step'
	} else {
		'${native_compact_bytes}'
	}
}

// native_round_step_after_c: the statements that set RB[2] after a round's
// collection of NW words was copied back
fn native_round_step_after_c(rb string, nw string) string {
	if !native_par_item_step_on {
		return '${rb}[2] = ${native_compact_bytes};'
	}
	return '${rb}[2] = ((cxn_bump*)ctx->arena)->step; if (${rb}[2] < 32 * ${nw}) ${rb}[2] = 32 * ${nw} > ${native_compact_bytes} ? ${native_compact_bytes} : 32 * ${nw};'
}

// native_sum_nolist_on (the same split): a comprehension a [\$sum …] folds
// pushes nothing, so its own array is the shared empty one, not an arena
// block a run (as a [\$first …]'s and a fused fold's): a row packing 2,000
// bytes, each a sum of eight, made 2,000 list headers a row, 32 KB of its
// worker's arena. CX_NATIVE_SUM_NOLIST=0 is the arm before.
const native_sum_nolist_on = os.getenv('CX_NATIVE_SUM_NOLIST') != '0'

// native_for_counted_on (the same split): a comprehension whose first
// generator is [\$range LO HI] makes its array at the range's count once (as
// one over a collection is sized to it), where the count is at most
// native_for_counted_max — cxn_push grew it by doubling from 8 and copied it
// each time: 32.7 KB bumped for a 2,000-word list. A filter yields fewer and
// leaves the rest unused. CX_NATIVE_FOR_COUNTED=0 is the arm before.
const native_for_counted_on = os.getenv('CX_NATIVE_FOR_COUNTED') != '0'
const native_for_counted_max = 65536

// native_pure_calls: the C calls a generated round may make that allocate
// nothing (arithmetic, its overflow checks, the float helpers, a float sink's block end) and the C
// keywords a call scan reads as names before '('
const native_pure_calls = ['cxn_f', 'cxn_u', 'cxn_add_ovf', 'cxn_sub_ovf', 'cxn_mul_ovf', 'cxn_sqrt',
	'sqrt', 'fabs', 'floor', 'ceil', 'trunc', 'round', 'cxn_blk_flush', 'if', 'for', 'while', 'switch', 'return',
	'sizeof']

// native_c_alloc_free: the C text S makes no call outside native_pure_calls
// and __builtin_* (an arena allocation, a host call, another def's call, a
// mark or a release each go through a call); ranges SKIP (start / end pairs,
// absolute offsets with S starting at BASE) are not read
fn native_c_alloc_free(s string, base int, skip []int) bool {
	mut i := 0
	for i < s.len {
		mut skipped := false
		for j := 0; j + 1 < skip.len; j += 2 {
			if base + i >= skip[j] && base + i < skip[j + 1] {
				i = skip[j + 1] - base
				skipped = true
				break
			}
		}
		if skipped {
			continue
		}
		c := s[i]
		if c.is_letter() || c == `_` {
			st := i
			for i < s.len && (s[i].is_letter() || s[i].is_digit() || s[i] == `_`) {
				i++
			}
			// a name inside a number's spelling (0x...ULL) or a member (a->b)
			mut k := i
			for k < s.len && s[k] == ` ` {
				k++
			}
			if k < s.len && s[k] == `(` {
				name := s[st..i]
				member := st >= 2 && s[st - 1] == `>` && s[st - 2] == `-`
				dot := st >= 1 && s[st - 1] == `.`
				if member || dot {
					return false
				}
				if !(name in native_pure_calls || name.starts_with('__builtin_')) {
					return false
				}
			}
			continue
		}
		if c.is_digit() {
			for i < s.len && (s[i].is_letter() || s[i].is_digit() || s[i] == `_`) {
				i++
			}
			continue
		}
		i++
	}
	return true
}

// loop_drop_mark: a [?loop] K whose body allocates nothing (its C makes no
// allocating call, its release blocks aside) has nothing to give back at a
// [continue] — its mark at the entry (b's MP0 .. MP1) and every release block
// are blanked (spaces keep every later offset). mandelbrot's escape loop ran
// a mark (an indirect call) a pixel and the release measure (four loads and
// two compares) every step around five floating-point operations
// (cx-private#2052, its time row 1.99 of Go's).
fn (mut g NGen) loop_drop_mark(k int, mp0 int, mp1 int) {
	rs := g.lcr[k] or { []int{} }
	g.lcr.delete(k)
	if mp1 <= mp0 || mp1 > g.b.len {
		return
	}
	for j := 0; j + 1 < rs.len; j += 2 {
		if rs[j] < mp1 || rs[j + 1] > g.b.len {
			return
		}
	}
	if !native_c_alloc_free(g.b.after(mp1), mp1, rs) {
		return
	}
	unsafe {
		mut p := &u8(g.b.data)
		for i in mp0 .. mp1 {
			if p[i] != `\n` {
				p[i] = ` `
			}
		}
		for j := 0; j + 1 < rs.len; j += 2 {
			for i in rs[j] .. rs[j + 1] {
				if p[i] != `\n` {
					p[i] = ` `
				}
			}
		}
	}
}

// loop_compact gives back, at a [continue], what the loop's steps allocated
// (cx-private#1934: n-body's main built a new bodies array every step and
// its 500,000 steps outgrew the call's arena, so the native run bailed and
// the whole call ran again on the compiled tree). When the steps since the
// last release have taken more than native_compact_bytes of the chunk, or
// have crossed into another chunk, the new values (VALS, in temporaries, of
// the loop names' shapes) are copied to the stack, the arena is released to
// the mark taken at the loop's entry, and they are copied back into the
// arena: nothing else the steps built is live after the [continue] (the loop
// names are the only values one step hands the next). Every value is copied
// whole, so one sharing a value an earlier step built still holds its own
// copy. Until then the step's garbage stays, bounded by the chunk.
fn (mut g NGen) loop_compact(lp NLoop, vals []string) {
	mut ptrs := []int{}
	for i, t in lp.types {
		if t.ptr() {
			ptrs << i
		}
	}
	g.fid++
	k := g.fid
	// the mark's [1] and [2] are the bump pointer and what the chunk had left
	// at the loop's entry: in the same chunk the pointer has moved by exactly
	// what left went down by; any other distance means another chunk
	// (cx-private#1934: 'more left' missed a fresh chunk with less left than
	// the mark's, and spectral-norm's rounds were never given back)
	// force (cx-private#2052): the step made host calls and a loop value is
	// or holds a string — a host's string answer lives outside the arena
	// (its header points at the node's bytes, the node held for it), so the
	// arena's growth never says the round's answers gathered: every such
	// round releases, the strings copied whole (regex-redux's five
	// substitutions, each a whole host answer)
	bq := if lp.bq != '' { lp.bq } else { '${native_compact_bytes}' }
	cond := if lp.force { '1' } else { '(int64_t)((uintptr_t)lb${k}->cur - (uintptr_t)${lp.mk}[1]) != ${lp.mk}[2] - lb${k}->left || lb${k}->left < ${lp.mk}[2] - ${bq}' }
	g.b.writeln('  { cxn_bump* lb${k} = (cxn_bump*)ctx->arena; (void)lb${k}; if (${cond}) {')
	defer {
		g.b.writeln('  } }')
	}
	if ptrs.len == 0 {
		g.b.writeln('  ctx->release(ctx->arena, ${lp.mk});')
		if lp.post != '' {
			g.b.writeln(lp.post)
		}
		return
	}
	// the copy sits on the C stack up to native_compact_words_max words,
	// else in one malloc'd block for the release's span (a whole string of
	// megabytes: regex-redux's)
	g.b.writeln('  { int64_t nw${k} = 0;')
	for i in ptrs {
		g.compact_size(lp.types[i], vals[i], 'nw${k}')
	}
	g.b.writeln('  uint64_t sb${k}[nw${k} <= ${native_compact_words_max} && nw${k} > 0 ? nw${k} : 1]; uint64_t* hb${k} = nw${k} > ${native_compact_words_max} ? (uint64_t*)malloc(8 * (size_t)nw${k}) : 0; uint64_t* sp${k} = hb${k} ? hb${k} : sb${k};')
	g.b.writeln('  if (nw${k} <= ${native_compact_words_max} || hb${k}) {')
	for i in ptrs {
		g.compact_copy(lp.types[i], vals[i], vals[i], 'sp${k}')
	}
	g.b.writeln('  ctx->release(ctx->arena, ${lp.mk});')
	for i in ptrs {
		g.compact_copy(lp.types[i], vals[i], vals[i], '')
	}
	if lp.bq != '' {
		// the values are NW words: the next compaction waits for four times
		// their bytes of steps (never past native_compact_bytes)
		g.b.writeln('  if (${lp.bq} < 32 * nw${k}) ${lp.bq} = 32 * nw${k} > ${native_compact_bytes} ? ${native_compact_bytes} : 32 * nw${k};')
	}
	if lp.post != '' {
		g.b.writeln(lp.post)
	}
	g.b.writeln('  } if (hb${k}) free(hb${k}); }')
}

// ty_has_str: a value of shape T is or holds a string
fn ty_has_str(t &NTy) bool {
	if isnil(t) {
		return false
	}
	if t.k == .str {
		return true
	}
	if !isnil(t.elem) && ty_has_str(t.elem) {
		return true
	}
	for ft in t.fts {
		if ty_has_str(ft) {
			return true
		}
	}
	return false
}

// compact_size adds to C variable NW the 8-byte words a copy of SRC (shape T) takes.
// native_opq_packable: a round's value of shape T carries opaque values only
// at its top level — the value itself, or a record's / tuple's direct fields
// — so a round's end can put them again (opq_pack). An array of opaque
// values or a nested record keeps the list as before.
fn native_opq_packable(t &NTy) bool {
	if isnil(t) {
		return false
	}
	if t.k == .opq {
		return true
	}
	if t.k in [.rec, .tup] {
		return t.fts.any(it.k == .opq) && t.fts.all(it.k == .opq || !ty_has_opq(it))
	}
	return false
}

// native_opq_slots: the C lvalues of the opaque words a value of shape T
// holds at its top level, W the value's own 8-byte word (an opaque index,
// or a record's pointer)
fn native_opq_slots(w string, t &NTy) []string {
	if t.k == .opq {
		return [w]
	}
	mut out := []string{}
	if t.k in [.rec, .tup] {
		for i, ft in t.fts {
			if ft.k == .opq {
				out << '((uint64_t*)(uintptr_t)(${w}))[${i}]'
			}
		}
	}
	return out
}

// opq_pack gives back, at a round's end, the round's opaque answers: the
// list goes back to length L0 (a C expression) with the values in SLOTS put
// again in order (the 'opack' host, as a [?loop]'s [continue] packs its
// opaque names, cx-private#2046 item I), and each slot then reads its new
// index L0 + j. A fold whose accumulator is an effect's answer, or a
// comprehension yielding one, otherwise kept every round's host answers to
// the call's end (cx-private#2052: fasta's write, mandelbrot's blocks).
fn (mut g NGen) opq_pack(l0 string, slots []string) {
	lv := g.t(nty(.i64_))
	g.b.writeln('  ${lv} = (int64_t)(${l0});')
	mut ovs := [lv]
	mut ots := [nty(.i64_)]
	for s in slots {
		ovs << s
		ots << nty(.opq)
	}
	g.gen_host_vals(ovs, ots, NHost{
		kind: 'opack'
		tys:  ots
		rt:   nty(.i64_)
	})
	if !g.ok {
		return
	}
	for j, s in slots {
		g.b.writeln('  ${s} = (uint64_t)(${lv} + ${j});')
	}
}

// opq_pack_held gives back a round's opaque answers as opq_pack does and puts the one yield in
// SLOT again — where the HOST says: the 'opackh' site answers the index it put the value at
// (L0), or, for a value that is a row of one of the call's sinks, the row's handle
// (native_sink_tag) with nothing put (P7 list cut (a),
// https://github.com/cx-home/cx-private/issues/2119: a [par] worker's 16,000 rows were 16,000
// values of its list beside the image). LC, the loop's count of yields the list holds, goes up
// for an index only.
fn (mut g NGen) opq_pack_held(l0 string, slot string, lc string) {
	lv := g.t(nty(.i64_))
	g.b.writeln('  ${lv} = (int64_t)(${l0});')
	r, _ := g.gen_host_vals([lv, slot], [nty(.i64_), nty(.opq)], NHost{
		kind: 'opackh'
		tys:  [nty(.i64_), nty(.opq)]
		rt:   nty(.i64_)
	})
	if !g.ok {
		return
	}
	g.b.writeln('  ${slot} = (uint64_t)(${r});')
	g.b.writeln('  if ((${slot} >> 62) != 1) ${lc}++;')
}

// for_round_release gives back, at a comprehension's round's end, what the
// round allocated once the rounds since the last release have taken
// native_compact_bytes of the chunk or crossed one (loop_compact's
// measure): the output collection OUT (shape an array of YT, compact) is
// copied to the stack, the arena released to the mark RM<RID> taken at the
// first round's yield, and OUT copied back, its capacity CAPV its length. A
// summed comprehension (SINK) has no collection to keep. mandelbrot's top
// yields append-file-bytes' answer per 64-row block and kept every block's
// rows: 1,163 MB at 16,000 against Go's 4.5 (cx-private#2052). A collection
// past native_compact_words_max is never copied, and it only grows, so the
// first measure that finds it too large sets RX<RID> and no later round
// measures it again (each measure walks the whole collection: O(n^2) in the
// rounds, cx-core-code#273).
// The measure starts at RB<RID> (the bump pointer, what the chunk had left,
// the garbage still allowed, the arena's chunk total): the mark at the first
// round, then the arena just after each copy back — the copy is live, not
// garbage. A round that finds the arena in another chunk than the base reads
// the arena (a mark into a scratch) and charges what the rounds since the
// base can have taken — the base chunk's rest, and the new chunks' bytes
// less what the current one has left — against the allowance: within it the
// base moves to the new chunk, past it the round releases. The copy back leaves the collection room to
// grow (capacity twice its length), so its next growth comes after as many
// rounds as it holds: a release a doubling at most (cx-private#2052,
// mandelbrot's time row). Measured from the mark with capacity = length, the
// next round's push grew the collection past half a chunk, and a collection
// whose copy took a chunk of its own crossed into another at the next
// allocation: past ~2,000 elements EVERY round released and copied the whole
// collection twice — O(n^2) in the rounds up to native_compact_words_max
// (mandelbrot 16000's 2,000-byte rows: 55 % of a built OUT's samples in
// memmove).
fn (mut g NGen) for_round_release(rid int, out string, capv string, yt &NTy, sink bool) {
	mk := 'rm${rid}'
	rb := 'rb${rid}'
	g.fid++
	k := g.fid
	g.b.writeln('  { cxn_bump* lb${k} = (cxn_bump*)ctx->arena; int rl${k} = 0; if (rk${rid} && !rx${rid}) {')
	g.b.writeln('  if ((int64_t)((uintptr_t)lb${k}->cur - (uintptr_t)${rb}[0]) == ${rb}[1] - lb${k}->left) { rl${k} = lb${k}->left < ${rb}[1] - ${rb}[2]; }')
	g.b.writeln('  else { int64_t tm${k}[5]; ctx->mark(ctx->arena, tm${k}); int64_t tk${k} = ${rb}[1] + (tm${k}[3] - ${rb}[3]) - tm${k}[2]; if (tk${k} > ${rb}[2]) rl${k} = 1; else { ${rb}[2] -= tk${k}; ${rb}[0] = tm${k}[1]; ${rb}[1] = tm${k}[2]; ${rb}[3] = tm${k}[3]; } } }')
	g.b.writeln('  if (rl${k}) {')
	if sink {
		g.b.writeln('  ctx->release(ctx->arena, ${mk});')
		g.b.writeln('  ${rb}[0] = ${mk}[1]; ${rb}[1] = ${mk}[2]; ${rb}[2] = ${native_round_step_c()}; ${rb}[3] = ${mk}[3];')
	} else {
		at := &NTy{
			k:    .arr
			elem: yt
		}
		g.b.writeln('  { int64_t nw${k} = 0;')
		g.compact_size(at, out, 'nw${k}')
		g.b.writeln('  if (nw${k} <= ${native_compact_words_max}) {')
		g.b.writeln('  uint64_t sb${k}[nw${k} > 0 ? nw${k} : 1]; uint64_t* sp${k} = sb${k};')
		g.compact_copy(at, out, out, 'sp${k}')
		g.b.writeln('  ctx->release(ctx->arena, ${mk});')
		g.grow_copy(at, out, capv)
		g.b.writeln('  rg${rid} = 1;')
		after := native_round_step_after_c(rb, 'nw${k}')
		g.b.writeln('  { int64_t tm${k}[5]; ctx->mark(ctx->arena, tm${k}); ${rb}[0] = tm${k}[1]; ${rb}[1] = tm${k}[2]; ${after} ${rb}[3] = tm${k}[3]; }')
		// too large for the stack copy: never released this loop, and the
		// output only grows — rx stops the measure, which walked the whole
		// collection every round (O(n^2) in the rounds; TPC-H q01's load over
		// SF1's 6 M rows, cx-core-code#273)
		g.b.writeln('  } else rx${rid} = 1; }')
	}
	g.b.writeln('  } }')
}

// for_drop_mark: a comprehension whose code (from R0, its round mark MP0 ..
// MP1 aside) makes no allocating call (native_c_alloc_free) has nothing to
// give back at a round's end: the mark is blanked (spaces keep every later
// offset) and the caller writes no release measure — its rk stays 0, so the
// end fit (rg) is never taken either. spectral-norm's rows sum
// [?for … [yield [* [$a $i $j] $uj]]] (arithmetic only) and paid the measure
// (four loads, two compares) at each of its 1,000 x 1,000 x 20 rounds
// (cx-private#2052: the ten-time read of native-fable-k/nomark, 67 vs 61 ms,
// when the measure grew a chunk-base compare)
fn (mut g NGen) for_drop_mark(r0 int, mp0 int, mp1 int) bool {
	if mp0 < r0 || mp1 <= mp0 || mp1 > g.b.len {
		return false
	}
	if !native_c_alloc_free(g.b.after(r0), r0, [mp0, mp1]) {
		return false
	}
	unsafe {
		mut p := &u8(g.b.data)
		for i in mp0 .. mp1 {
			if p[i] != `\n` {
				p[i] = ` `
			}
		}
	}
	return true
}

// rbv_drop_mark (cx-private#2120 S11c-2, CX_NATIVE_FOLD_FUSE part 3): a
// fused fold's round in a hoisted carry's arm (no join arm left in the turn)
// whose only allocating calls are rec-by-value self calls answering into the
// caller's stack words (rbv from RBV0: the callee's bump given back) keeps
// nothing — its first-turn cursor read (b's MP0 .. MP1) is blanked and the
// caller writes no lazy mark and no round release
fn (mut g NGen) rbv_drop_mark(r0 int, mp0 int, mp1 int, rbv0 int) bool {
	if mp0 < r0 || mp1 <= mp0 || mp1 > g.b.len {
		return false
	}
	mut skip := [mp0, mp1]
	for j := rbv0; j + 1 < g.rbv.len; j += 2 {
		a, b := g.rbv[j], g.rbv[j + 1]
		if a < r0 || b > g.b.len || b <= a {
			continue
		}
		seg := g.b.after(a)[..b - a]
		if seg.starts_with('    /* cxn rec by value */') && !seg.contains('cxn_alloc') {
			skip << a
			skip << b
		}
	}
	if skip.len == 2 || !native_c_alloc_free(g.b.after(r0), r0, skip) {
		return false
	}
	unsafe {
		mut p := &u8(g.b.data)
		for i in mp0 .. mp1 {
			if p[i] != `\n` {
				p[i] = ` `
			}
		}
	}
	return true
}

// native_for_round_top_on (https://github.com/cx-home/cx-private/issues/2119,
// the 16,000 peak split): a comprehension over [\$range LO HI] whose rounds
// release takes its round mark at the top of its first yielding round, not at
// that round's yield — what the first round built before its yield sat under
// the mark for the whole loop, so a [par] worker's claim held its first item's
// garbage beside the current item's (two 16 KB lists for items of 2,000
// words: 34.8 KB, a third page a worker). The first round's garbage goes back
// as every later round's does: the collection is copied whole past each
// release, and nothing else a round builds is read by another round.
// CX_NATIVE_FOR_ROUND_TOP=0 is the arm before.
const native_for_round_top_on = os.getenv('CX_NATIVE_FOR_ROUND_TOP') != '0'

// native_round_top_room: the bytes of the line a range generator's round top
// keeps for its mark
const native_round_top_room = 260

// native_round_mark_c: the mark a comprehension's first yielding round takes
// at its yield (its block is closed by the caller)
fn native_round_mark_c(rid int) string {
	return '  if (!rk${rid}) { ctx->mark(ctx->arena, rm${rid}); rm${rid}[4] = -1; rk${rid} = 1; rb${rid}[0] = rm${rid}[1]; rb${rid}[1] = rm${rid}[2]; rb${rid}[2] = ${native_round_step_c()}; rb${rid}[3] = rm${rid}[3];'
}

// for_round_top (native_for_round_top_on): the round mark written at the top
// of the round (the line of spaces P0 .. P1 the generator left there) and
// taken out of the yield's block at MP0, each in place and to its own length —
// rk is still set at the yield, so a round that yields nothing marks again at
// the next round's top
fn (mut g NGen) for_round_top(rid int, p0 int, p1 int, mp0 int) {
	top := '  if (!rk${rid}) { ctx->mark(ctx->arena, rm${rid}); rm${rid}[4] = -1; rb${rid}[0] = rm${rid}[1]; rb${rid}[1] = rm${rid}[2]; rb${rid}[2] = ${native_round_step_c()}; rb${rid}[3] = rm${rid}[3]; }'
	old := native_round_mark_c(rid)
	mut at := '  if (!rk${rid}) { rk${rid} = 1;'
	if p0 < 0 || p1 - p0 <= top.len || p1 > mp0 || mp0 + old.len > g.b.len || at.len > old.len {
		return
	}
	if unsafe { tos(&u8(g.b.data) + mp0, old.len) } != old {
		return
	}
	at += ' '.repeat(old.len - at.len)
	unsafe {
		vmemcpy(&u8(g.b.data) + p0, top.str, top.len)
		vmemcpy(&u8(g.b.data) + mp0, at.str, at.len)
	}
}

// for_no_list (native_sum_nolist_on): a summed comprehension pushes nothing —
// the line that allocated its own array (ALEN bytes at APOS) is written again
// in place, to its own length, as the shared empty one
fn (mut g NGen) for_no_list(out string, capv string, apos int, alen int) {
	if !native_sum_nolist_on {
		return
	}
	mut repl := '  ${out} = &cxn_empty_tree; ${capv} = 0;'
	if alen > repl.len && apos + alen <= g.b.len {
		repl += ' '.repeat(alen - 1 - repl.len) + '\n'
		unsafe { vmemcpy(&u8(g.b.data) + apos, repl.str, alen) }
	}
}

// for_end_fit: a comprehension whose round-release copied its collection
// back with room to grow (RG<RID>) ends with that room unused — the
// collection is copied once more at its length after a release to the mark,
// so a caller that keeps it (mandelbrot's rows: 64 rows a block, each yielded
// whole) holds no slack, and the last rounds' garbage goes back too
fn (mut g NGen) for_end_fit(rid int, out string, capv string, yt &NTy) {
	g.fid++
	k := g.fid
	at := &NTy{
		k:    .arr
		elem: yt
	}
	g.b.writeln('  if (rg${rid} && rk${rid} && !rx${rid} && ${capv} > ${out}->n) { int64_t nw${k} = 0;')
	g.compact_size(at, out, 'nw${k}')
	g.b.writeln('  if (nw${k} <= ${native_compact_words_max}) {')
	g.b.writeln('  uint64_t sb${k}[nw${k} > 0 ? nw${k} : 1]; uint64_t* sp${k} = sb${k};')
	g.compact_copy(at, out, out, 'sp${k}')
	g.b.writeln('  ctx->release(ctx->arena, rm${rid});')
	g.compact_copy(at, out, out, '')
	g.b.writeln('  ${capv} = ${out}->n; } }')
}

// grow_copy copies the collection OUT (shape T, an array) from the stack
// copy into the arena with capacity twice its length (8 at least) and sets
// CAPV to that capacity: the rounds after a release push into room the copy
// left, so the collection grows by doubling as it did before the release
// (for_round_release; its elements copied whole as compact_copy copies them)
fn (mut g NGen) grow_copy(t &NTy, out string, capv string) {
	g.fid++
	k := g.fid
	g.b.writeln('  { cxa* cs${k} = ${out}; int64_t cc${k} = cs${k}->n < 4 ? 8 : 2 * cs${k}->n; cxa* cd${k} = (cxa*)cxn_alloc(ctx, 16); if (!cd${k}) return 1; cd${k}->n = cs${k}->n;')
	g.b.writeln('  cd${k}->d = (uint64_t*)cxn_alloc(ctx, 8 * cc${k}); if (!cd${k}->d) return 1;')
	if t.elem.ptr() {
		g.b.writeln('  for (int64_t cj${k} = 0; cj${k} < cs${k}->n; cj${k}++) { ${ctype(t.elem)} ce${k};')
		g.compact_copy(t.elem, dec('cs${k}->d[cj${k}]', t.elem), 'ce${k}', '')
		g.b.writeln('  cd${k}->d[cj${k}] = ${enc('ce${k}', t.elem)}; }')
	} else {
		g.b.writeln('  if (cs${k}->n > 0) memcpy(cd${k}->d, cs${k}->d, 8 * (size_t)cs${k}->n);')
	}
	g.b.writeln('  ${out} = cd${k}; ${capv} = cc${k}; }')
}

fn (mut g NGen) compact_size(t &NTy, src string, nw string) {
	g.fid++
	k := g.fid
	match t.k {
		.arr {
			g.b.writeln('  { cxa* zs${k} = ${src}; ${nw} += 2 + zs${k}->n;')
			if t.elem.ptr() {
				g.b.writeln('  for (int64_t zj${k} = 0; zj${k} < zs${k}->n; zj${k}++) {')
				g.compact_size(t.elem, dec('zs${k}->d[zj${k}]', t.elem), nw)
				g.b.writeln('  }')
			}
			g.b.writeln('  }')
		}
		.rec, .tup {
			g.b.writeln('  { uint64_t* zs${k} = ${src}; ${nw} += ${t.fts.len};')
			for i, ft in t.fts {
				if ft.ptr() {
					g.compact_size(ft, dec('zs${k}[${i}]', ft), nw)
				}
			}
			g.b.writeln('  }')
		}
		.str {
			// the header's two words and the bytes, in words
			g.b.writeln('  { cxs* zs${k} = ${src}; ${nw} += 2 + (zs${k}->n + 7) / 8; }')
		}
		else {}
	}
}

// compact_copy copies SRC (shape T, a record, tuple or array) into DST: from
// the stack buffer's bump pointer SP, or from the arena when SP is ''.
fn (mut g NGen) compact_copy(t &NTy, src string, dst string, sp string) {
	g.fid++
	k := g.fid
	match t.k {
		.arr {
			g.b.writeln('  { cxa* cs${k} = ${src}; cxa* cd${k};')
			if sp != '' {
				g.b.writeln('  cd${k} = (cxa*)${sp}; ${sp} += 2; cd${k}->n = cs${k}->n; cd${k}->d = ${sp}; ${sp} += cs${k}->n;')
			} else {
				g.b.writeln('  cd${k} = (cxa*)cxn_alloc(ctx, 16); if (!cd${k}) return 1; cd${k}->n = cs${k}->n;')
				g.b.writeln('  cd${k}->d = cs${k}->n > 0 ? (uint64_t*)cxn_alloc(ctx, 8 * cs${k}->n) : 0; if (cs${k}->n > 0 && !cd${k}->d) return 1;')
			}
			if t.elem.ptr() {
				g.b.writeln('  for (int64_t cj${k} = 0; cj${k} < cs${k}->n; cj${k}++) { ${ctype(t.elem)} ce${k};')
				g.compact_copy(t.elem, dec('cs${k}->d[cj${k}]', t.elem), 'ce${k}', sp)
				g.b.writeln('  cd${k}->d[cj${k}] = ${enc('ce${k}', t.elem)}; }')
			} else {
				g.b.writeln('  if (cs${k}->n > 0) memcpy(cd${k}->d, cs${k}->d, 8 * (size_t)cs${k}->n);')
			}
			g.b.writeln('  ${dst} = cd${k}; }')
		}
		.rec, .tup {
			n := t.fts.len
			g.b.writeln('  { uint64_t* cs${k} = ${src}; uint64_t* cd${k};')
			if sp != '' {
				g.b.writeln('  cd${k} = ${sp}; ${sp} += ${n};')
			} else {
				g.b.writeln('  cd${k} = (uint64_t*)cxn_alloc(ctx, ${8 * n}); if (!cd${k}) return 1;')
			}
			for i, ft in t.fts {
				if ft.ptr() {
					g.b.writeln('  { ${ctype(ft)} ce${k}_${i};')
					g.compact_copy(ft, dec('cs${k}[${i}]', ft), 'ce${k}_${i}', sp)
					g.b.writeln('  cd${k}[${i}] = ${enc('ce${k}_${i}', ft)}; }')
				} else {
					g.b.writeln('  cd${k}[${i}] = cs${k}[${i}];')
				}
			}
			g.b.writeln('  ${dst} = cd${k}; }')
		}
		.str {
			// the header and the bytes copied: a string that pointed at a
			// host answer's bytes (its node held for it) or at another
			// string's is whole on its own after the copy
			g.b.writeln('  { cxs* cs${k} = ${src}; cxs* cd${k};')
			if sp != '' {
				g.b.writeln('  cd${k} = (cxs*)${sp}; ${sp} += 2; cd${k}->n = cs${k}->n; cd${k}->p = (const uint8_t*)${sp}; if (cs${k}->n) memcpy((void*)${sp}, cs${k}->p, (size_t)cs${k}->n); ${sp} += (cs${k}->n + 7) / 8;')
			} else {
				g.b.writeln('  cd${k} = (cxs*)cxn_alloc(ctx, 16); if (!cd${k}) return 1; cd${k}->n = cs${k}->n;')
				g.b.writeln('  cd${k}->p = cs${k}->n > 0 ? (const uint8_t*)cxn_alloc(ctx, cs${k}->n) : 0; if (cs${k}->n > 0 && !cd${k}->p) return 1;')
				g.b.writeln('  if (cs${k}->n > 0) memcpy((void*)cd${k}->p, cs${k}->p, (size_t)cs${k}->n);')
			}
			g.b.writeln('  ${dst} = cd${k}; }')
		}
		else {}
	}
}

fn n_shadowed(ds &Scope, name string) bool {
	return !isnil(ds) && (name in ds.closures || name in ds.bindings)
}

// native_train_sign: the training run of `cx build --native` signs a def at
// its first call's answer (cx-private#1934): generated then, the host calls
// it makes to defs that call made run are typed by their noted answers
// (rhint_of), which the image carries as seeds for OUT.
fn native_train_sign(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, prog &ProgramState, cenv &MatchEnv) {
	if native_trace {
		native_tr('cx-native: train sign state ${native_state(cd)} runs ${cd.runs} bails ${cd.bails} nparam ${cd.nparam}')
	}
	if !native_train_sign_first(cd) {
		return
	}
	native_try_x(cd, ds, cap, args, prog, unsafe { nil }, cenv, true) or {}
}

// native_train_sign_first: the run that finished is the def's first to try
// its signing (an atomic exchange of native.tsign), the def untried and never
// bailed. It read the run count at 1 before (cx-core-code#311): [par] workers
// finishing the def's first runs together each read the count past 1 and
// none signed it — binary-trees' image carried no tree/1 seed and OUT refused
// tree's self call ('refused at self call tree: no noted answer').
fn native_train_sign_first(cd &CompiledDef) bool {
	if native_state(cd) != 0 || cd.runs < 1 || C.atomic_load_u64(voidptr(&cd.bails)) > 0 {
		return false
	}
	mut cdm := unsafe { &CompiledDef(cd) }
	return C.atomic_exchange_u32(voidptr(&cdm.native.tsign), 1) == 0
}

// native_train_eff_unsigned: the training run has not tried to sign impure def
// CD yet (cx-private#2047)
@[inline]
fn native_train_eff_unsigned(cd &CompiledDef) bool {
	return native_state(cd) == 0
}

// native_train_sign_eff signs an impure def after its first call, which the
// walker made (cx-private#2047, the design §1): the training run never runs an
// impure def native, so its effects act once, on the walker, and the
// signature is the shapes of that call's arguments; the callees the call ran
// have noted answers by then, and the image carries them as seeds for OUT, as
// native_train_sign's are
fn native_train_sign_eff(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, mut env MatchEnv) {
	if native_trace {
		native_tr('cx-native: train sign impure state ${native_state(cd)} nparam ${cd.nparam}')
	}
	if native_state(cd) != 0 || args.len != cd.nparam {
		return
	}
	native_try_x(cd, ds, cap, args, env.state, unsafe { nil }, &env, true) or {}
}

// native_train_sign_hosted:the training run signs a walker-hosted body at its
// first run's answer, as native_train_sign signs a def (cx-private#1934
// lever 10): a built executable signs a body at its first run (native_hot_runs
// 0), so a body a program runs once — n-body's [?const pairs …] at the
// module's load — is generated here too and the image holds it, where the
// executable compiled it at run time. Its free names are read from the
// evaluating frame, as native_try_hosted reads them.
fn native_train_sign_hosted(cd &CompiledDef, ds &Scope, mut env MatchEnv) {
	if native_trace {
		native_tr('cx-native: train sign hosted state ${native_state(cd)} runs ${cd.runs} bails ${cd.bails}')
	}
	if native_state(cd) != 0 || cd.runs != 1 || cd.bails > 0 {
		return
	}
	native_try_x(cd, ds, unsafe { &map[string]cx.Node(nil) }, []cx.Node{}, env.state, &env, &env,
		true) or {}
}

// rhint_of is the callee's noted answer as generation reads it: the shape a
// compiled run of it answered, else the image's seed for the callee's name
// and arity (OUT, before any run of it), else nil. Every answer read is
// recorded as a seed, so the training run's emit and OUT's generation at
// the first call read the same shapes and compute the same key. A seed is a
// hint like the note: a host answer outside the shape bails the call.
fn (mut g NGen) rhint_of(cl &Closure, name string) &NTy {
	cd := cl.compiled()
	if isnil(cd) {
		return unsafe { nil }
	}
	sk := '${name}/${cl.params.len}'
	g.odef = true
	mut rh := cd.native.rhint
	if isnil(rh) {
		if seed := native_seed_of(sk) {
			rh = seed
			mut cdm := unsafe { &CompiledDef(cd) }
			cdm.native.rhint = seed
			cdm.native.rtried = true
			if native_trace {
				native_tr('cx-native: seed ${sk} ${native_ty_seed(seed)}')
			}
		}
	}
	if !isnil(rh) {
		g_native_seeds[sk] = native_ty_seed(rh)
	}
	return rh
}

// native_seed_of answers the image's seed for a callee name/arity (the
// table's cxn_aot_seeds; every other cx binary has none).
fn native_seed_of(sk string) ?&NTy {
	if !g_native_seed_read {
		g_native_seed_read = true
		text := unsafe { cstring_to_vstring(C.cxn_aot_seeds()) }
		for line in text.split_into_lines() {
			if idx := line.index('\t') {
				g_native_seed_in[line[..idx]] = line[idx + 1..]
			}
		}
	}
	seed := g_native_seed_in[sk] or { return none }
	return native_ty_of_seed(seed)
}

// native_seeds_write writes the seeds read so far to the emit dir
// (seeds.txt: `name/arity<TAB>seed` per line), for `cx build --native` to
// put in the table.
fn native_seeds_write() ! {
	g_native_mu.lock()
	mut ks := g_native_seeds.keys()
	ks.sort()
	mut s := strings.new_builder(256)
	for k in ks {
		s.writeln('${k}\t${g_native_seeds[k]}')
	}
	g_native_mu.unlock()
	os.write_file(os.join_path(native_emit_dir, 'seeds.txt'), s.str())!
}

// native_ty_seed is a shape's seed text: its key with the marks the key
// leaves out (they shape the collections the generated code builds, so a
// seed without them would generate another source than the note did):
// n i f b s o e R, r{<len>:<key>=<seed>;…}, A[m<len>:<mark>;<seed>] /
// S[…] for an array / a sequence, T(<seed>;…).
fn native_ty_seed(t &NTy) string {
	return match t.k {
		.rec {
			mut s := 'r{'
			for i, k in t.keys {
				s += '${k.len}:${k}=${native_ty_seed(t.fts[i])};'
			}
			s + '}'
		}
		.arr {
			pre := if t.array { 'A[' } else { 'S[' }
			pre + 'm${t.mark.len}:${t.mark};' + native_ty_seed(t.elem) + ']'
		}
		.tup {
			mut s := 'T('
			for ft in t.fts {
				s += native_ty_seed(ft) + ';'
			}
			s + ')'
		}
		else {
			t.key()
		}
	}
}

// native_ty_of_seed reads a seed text back; none when it is not one.
fn native_ty_of_seed(s string) ?&NTy {
	mut p := NSeedParser{
		s: s
	}
	t := p.parse()?
	if p.i != s.len {
		return none
	}
	return t
}

struct NSeedParser {
	s string
mut:
	i int
	// tys: the types a record's host sites have read, by their text (rec_ty)
	tys map[string]&NTy
}

fn (mut p NSeedParser) take(c rune) bool {
	if p.i < p.s.len && p.s[p.i] == u8(c) {
		p.i++
		return true
	}
	return false
}

// counted reads `<len>:<bytes>` and answers the bytes
fn (mut p NSeedParser) counted() ?string {
	start := p.i
	for p.i < p.s.len && p.s[p.i].is_digit() {
		p.i++
	}
	if p.i == start || !p.take(`:`) {
		return none
	}
	n := p.s[start..p.i - 1].int()
	if n < 0 || p.i + n > p.s.len {
		return none
	}
	v := p.s[p.i..p.i + n]
	p.i += n
	return v
}

fn (mut p NSeedParser) parse() ?&NTy {
	if p.i >= p.s.len {
		return none
	}
	c := rune(p.s[p.i])
	p.i++
	match c {
		`n` { return nty(.never) }
		`i` { return nty(.i64_) }
		`f` { return nty(.f64_) }
		`b` { return nty(.bool_) }
		`s` { return nty(.str) }
		`o` { return nty(.opq) }
		`e` {
			return &NTy{
				k:    .opq
				errv: true
			}
		}
		`m` {
			return nty_merr()
		}
		`R` { return nty(.tree) }
		`r` {
			if !p.take(`{`) {
				return none
			}
			mut keys := []string{}
			mut fts := []&NTy{}
			for !p.take(`}`) {
				k := p.counted()?
				if !p.take(`=`) {
					return none
				}
				ft := p.parse()?
				if !p.take(`;`) {
					return none
				}
				keys << k
				fts << ft
			}
			return &NTy{
				k:    .rec
				keys: keys
				fts:  fts
			}
		}
		`A`, `S` {
			if !p.take(`[`) || !p.take(`m`) {
				return none
			}
			mark := p.counted()?
			if !p.take(`;`) {
				return none
			}
			el := p.parse()?
			if !p.take(`]`) {
				return none
			}
			return &NTy{
				k:     .arr
				elem:  el
				array: c == `A`
				mark:  mark
			}
		}
		`T` {
			if !p.take(`(`) {
				return none
			}
			mut fts := []&NTy{}
			for !p.take(`)`) {
				ft := p.parse()?
				if !p.take(`;`) {
					return none
				}
				fts << ft
			}
			return &NTy{
				k:   .tup
				fts: fts
			}
		}
		else { return none }
	}
}

// ── lever 8b (cx-private#1934): the held answer ──────────────────────────
// A native tree answer a [?let] binds stays in the arena that built it: the
// NHold owns the arena, the root and the type; the walker's slot holds a Node
// of kind NativeHeld over it (cxdm.md §2.10, cx-core-data's native_held.v),
// forced once by native_held_force for a general reader, released once by
// native_held_release at the binding's exit. Only an answer whose memory is
// all this call's own is held: scalar arguments only, no free names, no
// given or opaque nodes — nothing in the arena points outside it, and no
// later call's answer points into it (a callee over a held argument answers
// a copy, from_native).
struct NHold {
mut:
	arena NArena
	root  u64
	t     &NTy = unsafe { nil }
	freed bool
}

fn native_held_of(a cx.Node) &NHold {
	return unsafe { &NHold(a.native_held().handle) }
}

fn native_holdable(cd &CompiledDef, ni &NIn) bool {
	if isnil(cd.native.res) || cd.native.res.k != .tree {
		return false
	}
	if cd.native.frees.len > 0 || ni.cg.len > 0 || !isnil(ni.gv) || ni.opqs.len > 0 {
		return false
	}
	for t in cd.native.sig {
		if t.k != .i64_ && t.k != .f64_ && t.k != .bool_ {
			return false
		}
	}
	return true
}

// native_hold_answer moves the call's arena into a holder and answers the held
// node; the call's own arena is left empty for its defer
fn native_hold_answer(mut ni NIn, root u64, t &NTy) cx.Node {
	mut hd := &NHold{
		root: root
		t:    unsafe { t }
	}
	hd.arena = ni.arena
	ni.arena = NArena{
		chunks: unsafe { native_no_u64s }
		spare:  unsafe { native_no_ptrs }
	}
	if native_trace {
		native_tr('cx-native: held tree answer (${hd.arena.total} bytes in its arena)')
	}
	return cx.mk_native_held(cx.new_native_held(t.key(), voidptr(hd), native_held_force,
		native_held_release))
}

// native_held_force materialises the held tree as nested arrays (the walker's
// shape of it) — once, by NativeHeld.force
fn native_held_force(h voidptr) cx.Node {
	hd := unsafe { &NHold(h) }
	if hd.freed {
		panic('cx-native: a held tree forced after its arena was released (lever 8b)')
	}
	if native_trace {
		native_tr('cx-native: held tree forced')
	}
	ni := NIn{
		opqs: unsafe { native_no_nodes }
		cg:   unsafe { native_no_caches }
	}
	return ni.from_native(hd.root, hd.t)
}

// native_held_release gives the arena back, once
fn native_held_release(h voidptr) {
	mut hd := unsafe { &NHold(h) }
	if hd.freed {
		return
	}
	hd.freed = true
	hd.arena.free_all()
}

// ── [?fn] values inlined (cx-private#2051) ───────────────────────────────────
// A [?let] binding a [?fn] value that the rest of the let only ever calls
// ([$p 'vx'] in n-body's offset) binds nothing: each call is the lambda's
// body generated in place, its parameters the holder's slots the compiler
// gave them (CN.fbody / CN.pslots), a literal argument read as the literal
// (NGen.plit) so a record member read by it is a field read. A read of the
// value that is not a call, a capture of it by another closure, or a hosted
// node that would read it fails the attempt, and the let is generated again
// with the value hosted as before.

// let_inlines_fn: the let binds a [?fn] value the attempt can inline
fn (g &NGen) let_inlines_fn(n &CN) bool {
	for i, _ in n.slots {
		if g.fn_inlinable(n, i) {
			return true
		}
	}
	return false
}

// fn_inlinable: binding I of let N is a [?fn] value with a compiled body
// that the later bindings and the body only ever call
fn (g &NGen) fn_inlinable(n &CN, i int) bool {
	kid := n.kids[i]
	if kid.k != .iter_ || kid.name != 'fn_val' || isnil(kid.c.fbody) || kid.c.pslots.len == 0 {
		return false
	}
	for j := i + 1; j < n.kids.len; j++ {
		if !cn_only_calls(n.kids[j], n.slots[i]) {
			return false
		}
	}
	return true
}

// cn_only_calls: every read of SLOT below N is the head of a call_l
fn cn_only_calls(n &CN, slot int) bool {
	if isnil(n) {
		return true
	}
	if n.k == .local {
		return n.slot != slot
	}
	if n.k == .iter_ && n.name in ['fn_val', 'map_par', 'map_lazy'] && slot in n.slots {
		// captured by another closure: the value must exist
		return false
	}
	mut from := 0
	if n.k == .iter_ && n.name == 'call_l' && n.kids.len > 0 && n.kids[0].k == .local
		&& n.kids[0].slot == slot {
		from = 1
	}
	for j := from; j < n.kids.len; j++ {
		if !cn_only_calls(n.kids[j], slot) {
			return false
		}
	}
	if !isnil(n.c.fbody) && !cn_only_calls(n.c.fbody, slot) {
		return false
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if !cn_only_calls(st.expr, slot) || !cn_only_calls(st.skip, slot)
				|| !cn_only_calls(st.chunk, slot) {
				return false
			}
			if !isnil(st.bar) {
				if !cn_only_calls(st.bar.gkey, slot) {
					return false
				}
				for k in st.bar.keys {
					if !cn_only_calls(k, slot) {
						return false
					}
				}
			}
		}
		if !cn_only_calls(n.fr.yield, slot) {
			return false
		}
	}
	return true
}

// gen_let generates a [?let]: its bindings in order, then its body. With
// INLINE, a [?fn] value only ever called is recorded (g.fnv) and not built.
fn (mut g NGen) gen_let(n &CN, inline bool) (string, &NTy) {
	no := g.owned.len
	mut lown := []int{}
	mut lpg := []int{}
	for i, s in n.slots {
		if inline && g.fn_inlinable(n, i) {
			g.fnv[s] = n.kids[i]
			if native_trace {
				native_tr('cx-native: [?fn] value inlined at its calls')
			}
			continue
		}
		if n.kids[i].k == .iter_ && n.kids[i].name == 'async' && n.kids[i].kids.len == 1 {
			// a future whose body answers a scalar runs on a thread
			// (cx-private#2046 family C piece 5)
			if av, at := g.gen_async_thread(n.kids[i], s) {
				g.write_slot(s, at, av)
				continue
			}
		}
		// a binding whose value nests an effect call below its own head
		// (`[= $s [$bytes:to-string-utf8 [$io:read-bytes $in $size]]]`) and
		// holds no opaque value gives back the opaque answers made inside it:
		// the list goes back to its length before the value (the 'opack' host,
		// none put again). Native calls share the caller's list, so reverse-
		// complement's letters recursion kept every level's 1 MiB bytes chunk to
		// the outermost return (https://github.com/cx-home/cx-private/issues/2052).
		// A value that is one effect call (read-line's string) makes none.
		mut lob := ''
		if n.kids[i].kids.any(g.cn_has_eff(it)) {
			lob, _ = g.gen_host_vals([], [], NHost{
				kind: 'olen'
				rt:   nty(.i64_)
			})
			if !g.ok {
				return g.fail()
			}
		}
		mut unread := true
		for j in i + 1 .. n.kids.len {
			if own_reads_slot(n.kids[j], s, 0) {
				unread = false
				break
			}
		}
		g.nores_node = unsafe { nil }
		if unread {
			g.nores_node = voidptr(n.kids[i])
		}
		rvs0 := g.rvstack
		g.rvstack = unsafe { nil }
		if native_rec_value_on && n.kids[i].k == .call_d {
			mut mo := true
			for j in i + 1 .. n.kids.len {
				if !cn_member_only_rv(n.kids[j], s) {
					mo = false
					break
				}
			}
			if mo {
				g.rvstack = voidptr(n.kids[i])
			}
		}
		v, t := g.gen(n.kids[i])
		g.rvstack = rvs0
		g.nores_node = unsafe { nil }
		if !g.ok || t.k == .never {
			return g.fail()
		}
		if lob != '' && !ty_has_opq(t) {
			g.gen_host_vals([lob], [nty(.i64_)], NHost{
				kind: 'opack'
				tys:  [nty(.i64_)]
				rt:   nty(.i64_)
			})
			if !g.ok {
				return g.fail()
			}
		}
		g.write_slot(s, t, v)
		if t.k == .arr {
			// a collection a later 'eff' site may take: its place, filled
			// with a 'pgive' site only if one does (NGen.pgs)
			g.b.writeln('/*cxpg${g.pgs.len}*/')
			g.pgp[s + g.soff] = g.pgs.len
			g.pgs << NPGive{
				v: g.sv(s, t)
				t: t
			}
			lpg << s + g.soff
		}
		if voidptr(n.kids[i]) in g.rip_snaps {
			// a record of an owned fold's accumulator read by member
			// only: its pointer, for the in-place puts' checks
			g.rip_var[voidptr(n.kids[i])] = v
		}
		if g.owned.len > 0 && n.kids[i].k == .local && (n.kids[i].slot + g.soff) in g.owned {
			// a name bound to the fold's accumulator is the accumulator
			g.owned << s + g.soff
		}
		if t.k == .opq && t.num && !t.errv && !t.merr && compiled_owns(n.kids[i])
			&& own_name_reads_ok(n, s, 0) {
			// a name bound to a fresh `+ - *` answer holds a number of its
			// own (cx-private#2052, gen_own_name)
			g.own_names[s + g.soff] = n
			lown << s + g.soff
		}
	}
	r, rt := g.gen(n.kids[n.kids.len - 1])
	g.owned.trim(no)
	for s in lown {
		g.own_names.delete(s)
	}
	for s in lpg {
		// the let's scope ends: no later site takes its names
		g.pgp.delete(s)
	}
	return r, rt
}

// gen_fn_inline is a call of an inlined [?fn] value: the arguments into the
// parameters' slots (a literal kept as the literal), then the body
fn (mut g NGen) gen_fn_inline(fv &CN, args []&CN) (string, &NTy) {
	if isnil(fv.c.fbody) || fv.c.pslots.len != args.len {
		g.why = 'call_l: the arguments'
		return g.fail()
	}
	for i, a in args {
		s := fv.c.pslots[i]
		if a.k == .lit {
			g.plit[s] = a
			continue
		}
		v, t := g.gen(a)
		if !g.ok || t.k == .never {
			return g.fail()
		}
		g.plit.delete(s)
		g.write_slot(s, t, v)
	}
	r, rt := g.gen(fv.c.fbody)
	for s in fv.c.pslots {
		g.plit.delete(s)
	}
	return r, rt
}

// lit_key answers the string a node reads as: a string literal, or an
// inlined call's parameter bound to one
fn (g &NGen) lit_key(n &CN) ?string {
	if isnil(n) {
		return none
	}
	mut l := n
	if l.k == .local {
		l = g.plit[l.slot] or { return none }
	}
	if l.k == .lit && l.v.is_scalar_node()
		&& l.v.scalar_node().data_type == cx.ScalarType.string_type
		&& l.v.scalar_node().value.is_string() {
		return l.v.scalar_node().value.string_value()
	}
	return none
}

// THE LOOP'S OWN STATE (cx-private#2051, the loop arm). n-body's main hands
// its [?loop] name $bodies to advance every round, and advance's fold copied
// its init — the five bodies — before its first step (reduce_fold's owned
// accumulator): 500,000 copies of the state, ~11 ns a step, the loop's whole
// gap to Go's time. A loop name whose value every round is the round's own
// fresh value (loop_fresh) and that the body reads once a round
// (loop_reads_once) is the loop's own after its first round: the flag
// `lo<k>_<i>` is 0 at the loop's entry and 1 after every [continue], and a
// fold whose init is that name (or an inlined def's parameter bound to it)
// copies the init while the flag is 0 only — the first round's value is the
// caller's (n-body's $start, read after the loop), every later round's is
// the step's own, held by nothing else.

// loop_fresh: every [continue] of loop N — none of a loop nested in it —
// gives name I a value the round builds itself: a comprehension whose yield
// is a record literal, a plain pure def's call whose body (through [?let]
// tails and [?if] arms) is one, or the name itself (the state kept, a bare
// [continue] too). Nothing older than the round holds such a value.
fn (mut g NGen) loop_fresh(n &CN, i int) bool {
	mut conts := []&CN{}
	cn_conts(n.kids[n.kids.len - 1], mut conts)
	if conts.len == 0 {
		return false
	}
	for c in conts {
		if c.kids.len == 0 {
			continue
		}
		if c.kids.len != n.slots.len || !g.fresh_value(c.kids[i], n.slots[i], g.ds, 0) {
			return false
		}
	}
	return true
}

// native_counted_on: a [?loop] bounded by its own counter makes no signal poll
// (CX_NATIVE_COUNTED_LOOP=0: every loop head polls, the path before; read when a
// unit is generated). native_counted_max: the most rounds such a loop may run.
const native_counted_on = os.getenv('CX_NATIVE_COUNTED_LOOP') != '0'
const native_counted_max = 4096

// native_rip_same_on: a record written in place is not written the members
// it already holds (gen_rip_put, gen_rip_yield; CX_NATIVE_RIP_SAME=0: every
// member is written, the path before; read when a unit is generated)
const native_rip_same_on = os.getenv('CX_NATIVE_RIP_SAME') != '0'

// cn_lit_int: N is an int literal — its value
fn cn_lit_int(n &CN) ?i64 {
	if isnil(n) || n.k != .lit || !n.v.is_scalar_node() {
		return none
	}
	v := n.v.scalar_value()
	if v.kind() != .int_kind {
		return none
	}
	return v.int_value()
}

// CountedWalk reads a loop body for cn_loop_counted: the loop name's slot and
// place, then what its [continue]s agree on — one literal step C, one guard
// (the literal L the name is tested against, an equality or an order).
struct CountedWalk {
	slot   int
	idx    int
	nslots int
mut:
	ok    bool = true
	conts int
	c     i64
	l     i64
	order bool
}

// counted_guard: COND tests the loop name against an int literal — the literal,
// whether the test is an order (`<` / `>=`: the name below the literal) or an
// equality, and which arm runs only while the name has not come to the literal
// (1: then, 2: else); arm 0 for any other condition.
fn (w &CountedWalk) counted_guard(cond &CN) (i64, bool, int) {
	if isnil(cond) || cond.k != .op || cond.kids.len != 2 {
		return 0, false, 0
	}
	a := cond.kids[0]
	b := cond.kids[1]
	if isnil(a) || isnil(b) {
		return 0, false, 0
	}
	if cond.name == '=' || cond.name == '!=' {
		mut l := i64(0)
		if a.k == .local && a.slot == w.slot {
			l = cn_lit_int(b) or { return 0, false, 0 }
		} else if b.k == .local && b.slot == w.slot {
			l = cn_lit_int(a) or { return 0, false, 0 }
		} else {
			return 0, false, 0
		}
		return l, false, if cond.name == '=' { 2 } else { 1 }
	}
	if (cond.name == '<' || cond.name == '>=') && a.k == .local && a.slot == w.slot {
		l := cn_lit_int(b) or { return 0, false, 0 }
		return l, true, if cond.name == '<' { 1 } else { 2 }
	}
	return 0, false, 0
}

// walk reads N of the loop body; GUARDED: N runs only while the loop name has
// not come to the literal GL (GORDER: an order test) — the outermost such test
// above N. Every [continue] must sit under one, give the name `[+ name C]` for
// one literal C above 0, and all of them under the same test's literal; a
// [continue] of a nested loop is that loop's own.
fn (mut w CountedWalk) walk(n &CN, guarded bool, gl i64, gorder bool) {
	if isnil(n) || !w.ok || n.k == .loop_ {
		return
	}
	if n.k == .cont {
		if !guarded || n.kids.len != w.nslots {
			w.ok = false
			return
		}
		k := n.kids[w.idx]
		if isnil(k) || k.k != .op || k.name != '+' || k.kids.len != 2 || isnil(k.kids[0])
			|| isnil(k.kids[1]) {
			w.ok = false
			return
		}
		mut c := i64(0)
		if k.kids[0].k == .local && k.kids[0].slot == w.slot {
			c = cn_lit_int(k.kids[1]) or { 0 }
		} else if k.kids[1].k == .local && k.kids[1].slot == w.slot {
			c = cn_lit_int(k.kids[0]) or { 0 }
		}
		if c <= 0 || (w.conts > 0 && (c != w.c || gl != w.l || gorder != w.order)) {
			w.ok = false
			return
		}
		w.c = c
		w.l = gl
		w.order = gorder
		w.conts++
		for kid in n.kids {
			w.walk(kid, guarded, gl, gorder)
		}
		return
	}
	if n.k == .if_ && n.kids.len == 3 {
		l, order, arm := w.counted_guard(n.kids[0])
		w.walk(n.kids[0], guarded, gl, gorder)
		if arm != 0 && !guarded {
			w.walk(n.kids[1], arm == 1, l, order)
			w.walk(n.kids[2], arm == 2, l, order)
			return
		}
		w.walk(n.kids[1], guarded, gl, gorder)
		w.walk(n.kids[2], guarded, gl, gorder)
		return
	}
	for kid in n.kids {
		w.walk(kid, guarded, gl, gorder)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			w.walk(st.expr, guarded, gl, gorder)
			w.walk(st.skip, guarded, gl, gorder)
			w.walk(st.chunk, guarded, gl, gorder)
		}
		w.walk(n.fr.yield, guarded, gl, gorder)
	}
	if !isnil(n.c.fbody) {
		w.walk(n.c.fbody, guarded, gl, gorder)
	}
}

// cn_loop_counted reports whether the [?loop] N is bounded by its own counter
// (https://github.com/cx-home/cx-private/issues/2052, mandelbrot's escape loop):
// one of its names starts at an int literal A; every [continue] of the loop gives
// it `[+ name C]` for one literal C above 0 and runs only while the name has not
// come to one literal L — under the else of `[= name L]` (or the then of `!=`),
// L a whole number of steps from A, or under the then of `[< name L]` (the else
// of `>=`) — and L is native_counted_max steps from A at the most. The name
// takes A, A + C, … and at L no [continue] is reached: the loop ends by itself
// within that many rounds, so its head makes no signal poll (the loops around
// it poll). Any other loop: false.
fn cn_loop_counted(n &CN) bool {
	if isnil(n) || n.k != .loop_ || n.slots.len == 0 || n.kids.len != n.slots.len + 1 {
		return false
	}
	body := n.kids[n.kids.len - 1]
	for i, s in n.slots {
		a := cn_lit_int(n.kids[i]) or { continue }
		mut w := CountedWalk{
			slot:   s
			idx:    i
			nslots: n.slots.len
		}
		w.walk(body, false, 0, false)
		if !w.ok || w.conts == 0 || w.c <= 0 || w.l < a {
			continue
		}
		steps := (w.l - a + w.c - 1) / w.c
		if steps > native_counted_max || (!w.order && (w.l - a) % w.c != 0) {
			continue
		}
		return true
	}
	return false
}

// cn_conts collects the [continue] nodes of a loop body, not those of a
// loop nested in it
fn cn_conts(n &CN, mut out []&CN) {
	if isnil(n) || n.k == .loop_ {
		return
	}
	if n.k == .cont {
		out << n
	}
	for kid in n.kids {
		cn_conts(kid, mut out)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			cn_conts(st.expr, mut out)
			cn_conts(st.skip, mut out)
			cn_conts(st.chunk, mut out)
		}
		cn_conts(n.fr.yield, mut out)
	}
}

// fresh_value: N is a value the round builds (loop_fresh), SLOT the loop
// name's slot in N's frame (-1: none)
fn (mut g NGen) fresh_value(n &CN, slot int, ds &Scope, depth int) bool {
	if isnil(n) || depth > 6 {
		return false
	}
	match n.k {
		.local {
			return slot >= 0 && n.slot == slot
		}
		.map_ {
			return true
		}
		.for_ {
			return !isnil(n.fr) && !isnil(n.fr.yield) && n.fr.yield.k == .map_
		}
		.let_ {
			return n.kids.len > 0 && g.fresh_value(n.kids[n.kids.len - 1], slot, ds, depth)
		}
		.if_ {
			return n.kids.len == 3 && g.fresh_value(n.kids[1], slot, ds, depth)
				&& g.fresh_value(n.kids[2], slot, ds, depth)
		}
		.call_d {
			clp := lo_inlined(n, ds) or { return false }
			cl := *clp
			mut ps := -1
			for i, kid in n.kids {
				if kid.k == .local && kid.slot == slot {
					ps = i
				}
			}
			return g.fresh_value(cl.compiled().root, ps, cl.defining_scope, depth + 1)
		}
		else {
			return false
		}
	}
}

// lo_inlined answers the plain pure def a call N names when gen_call_d
// inlines its body (NOwn.call's reading): none for a builtin, a forwarded
// stdlib verb, an impure or memoized def, a def with captures, or a call
// with keys or of a bound name
fn lo_inlined(n &CN, ds &Scope) ?&Closure {
	if isnil(ds) || n.c.keys.len > 0 || n.name in ds.bindings {
		return none
	}
	clp := scope_closure_ptr(ds, n.name)
	if isnil(clp) {
		return none
	}
	cl := *clp
	if cl.builtin_name != '' || cl.declared_impure || cl.has_effects || cl.is_idempotent
		|| cl.is_memo || cl.captured_len() > 0 || cl.params.len != n.kids.len
		|| isnil(cl.compiled()) || isnil(cl.compiled().root) {
		return none
	}
	if (native_forward_target(&cl) or { '' }) != '' {
		return none
	}
	return clp
}

// THE OWNED NAME (cx-private#2052, pi-digits). The owned limb lane built an
// answer in an operand's buffer only when that operand was itself a fresh
// `+ - *` answer (compiled_owns); a NAME was never owned, so the spigot's
// `[= $den [* $den $odd]]` and `[= $num [* $num $k]]` made a new limb array
// every term and left the old one to the collector — ~4.5 GB at 10,000
// digits, 12,914 collections, ~60 % of the OUT's time, where Go's
// denom.Mul(denom, y2) writes in place. A name holds a number of its own
// when every value it takes is the round's fresh number — a [?let] name
// bound to a `+ - *` answer, or a loop name every [continue] hands such a
// let name, a fresh answer or itself (the loop's entry copies the init once,
// so the caller's value is never written) — and every read of it is an
// operand of `+ - *`, a comparison or [$idiv], a [continue] value (once per
// [continue]) or the [break] value: nothing else ever holds its limbs. An
// operator whose operand is such a name's LAST read in the round (no read
// after it on any path, none in the other operand) builds in its buffer;
// compiled_big_op_owned hands a dead owned operand's buffer back.

const own_name_ops = ['+', '-', '*', '<', '<=', '>', '>=', '=', '!=']

// own_name_reads_ok: every read of SLOT under N is one gen_own_name allows
// (above) — never a [?let] name's value (an alias), a call's argument, an
// item, a cast's operand, nor any read inside a part that repeats within
// the round (a comprehension, a fold, a nested loop, a [?fn] value)
fn own_name_reads_ok(n &CN, slot int, depth int) bool {
	if isnil(n) {
		return true
	}
	if depth > 48 {
		return false
	}
	match n.k {
		.local {
			// a read no parent below allowed
			return n.slot != slot
		}
		.lit, .free {
			return true
		}
		.op, .call_b {
			allowed := if n.k == .op { n.name in own_name_ops } else { n.name == 'idiv'
				&& n.kids.len == 2 }
			for k in n.kids {
				if !isnil(k) && k.k == .local && k.slot == slot {
					if !allowed {
						return false
					}
					continue
				}
				if !own_name_reads_ok(k, slot, depth + 1) {
					return false
				}
			}
			return n.k == .op || !own_slots_read(n, slot)
		}
		.cont, .brk {
			mut seen := 0
			for k in n.kids {
				if !isnil(k) && k.k == .local && k.slot == slot {
					seen++
					continue
				}
				if !own_name_reads_ok(k, slot, depth + 1) {
					return false
				}
			}
			return seen <= 1
		}
		.let_, .if_, .logic {
			for k in n.kids {
				if !own_name_reads_ok(k, slot, depth + 1) {
					return false
				}
			}
			return true
		}
		else {
			// any other node: no read of the name anywhere under it
			return !own_reads_slot(n, slot, 0)
		}
	}
}

// own_slots_read: N reads SLOT through CN.slots (a .wlit / .fcomp hole, a
// call's bound names) — a let's and a loop's slots are its bindings, a
// [continue]'s the loop names it assigns (its values are its kids)
fn own_slots_read(n &CN, slot int) bool {
	return n.k !in [.let_, .loop_, .cont, .brk] && slot in n.slots
}

// own_reads_slot: any read of SLOT under N (kids, a comprehension's clauses
// and yield, a [?fn] value's body, slot holes)
fn own_reads_slot(n &CN, slot int, depth int) bool {
	if isnil(n) {
		return false
	}
	if depth > 48 {
		return true
	}
	if n.k == .local {
		return n.slot == slot
	}
	if own_slots_read(n, slot) {
		return true
	}
	for k in n.kids {
		if own_reads_slot(k, slot, depth + 1) {
			return true
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if own_reads_slot(st.expr, slot, depth + 1) || own_reads_slot(st.skip, slot, depth + 1)
				|| own_reads_slot(st.chunk, slot, depth + 1) {
				return true
			}
		}
		if own_reads_slot(n.fr.yield, slot, depth + 1) {
			return true
		}
	}
	return own_reads_slot(n.c.fbody, slot, depth + 1)
}

// own_loop_name: loop N's name I holds a number of its own — every
// [continue] of the loop (none of a loop nested in it) gives it a fresh
// `+ - *` answer, the name itself, or a [?let] name of the body bound to a
// fresh answer that holds one of its own; and its reads in the body pass
// own_name_reads_ok
fn (g &NGen) own_loop_name(n &CN, i int) bool {
	body := n.kids[n.kids.len - 1]
	s := n.slots[i]
	if !own_name_reads_ok(body, s, 0) {
		return false
	}
	mut conts := []&CN{}
	cn_conts(body, mut conts)
	if conts.len == 0 {
		return false
	}
	for c in conts {
		if c.kids.len != n.slots.len {
			// a bare [continue] keeps the state: a name written in place
			// before it would carry the operation's answer into the round
			return false
		}
		v := c.kids[i]
		if isnil(v) {
			return false
		}
		if compiled_owns(v) {
			continue
		}
		if v.k == .local && v.slot == s {
			continue
		}
		if v.k == .local {
			if lt := own_let_of(body, v.slot, 0) {
				if compiled_owns(lt.kids[lt.slots.index(v.slot)]) && own_name_reads_ok(lt, v.slot, 0) {
					continue
				}
			}
		}
		return false
	}
	return true
}

// own_let_of: the [?let] under N (not inside a nested loop) that binds SLOT
fn own_let_of(n &CN, slot int, depth int) ?&CN {
	if isnil(n) || depth > 48 || n.k == .loop_ {
		return none
	}
	if n.k == .let_ && slot in n.slots {
		return n
	}
	for k in n.kids {
		if l := own_let_of(k, slot, depth + 1) {
			return l
		}
	}
	return none
}

// op_owns_kids: NHost.own for an operator or [$idiv] site over KIDS — a
// fresh `+ - *` answer (compiled_owns), or a name holding a number of its
// own read here for the last time in the round (gen_own_name); a site that
// owns a name carries the mark '/* cxn own name */'
fn (mut g NGen) op_owns_kids(kids []&CN) []bool {
	mut own := []bool{cap: kids.len}
	mut named := false
	for i, k in kids {
		mut o := !isnil(k) && compiled_owns(k)
		if !o && !isnil(k) && k.k == .local && g.own_name_last(k, kids, i) {
			o = true
			named = true
		}
		own << o
	}
	if named {
		g.b.writeln('  /* cxn own name */')
	}
	return own
}

// own_name_last: the read K (KIDS[I]) of a name holding a number of its own
// is its last read in the round: the other operands never read it, and on no
// path through the name's region is it read after K
fn (g &NGen) own_name_last(k &CN, kids []&CN, i int) bool {
	root := g.own_names[k.slot + g.soff] or { return false }
	for j, o in kids {
		if j != i && own_reads_slot(o, k.slot, 0) {
			return false
		}
	}
	mut w := NLast{}
	w.walk(root, k, k.slot, 0)
	return w.seen && !w.bad
}

// NLast walks a region in evaluation order: seen once the site is passed,
// bad at a read of the name after it
struct NLast {
mut:
	seen bool
	bad  bool
}

fn (mut w NLast) walk(n &CN, site &CN, slot int, depth int) {
	if isnil(n) || w.bad {
		return
	}
	if depth > 48 {
		w.bad = true
		return
	}
	if voidptr(n) == voidptr(site) {
		w.seen = true
		return
	}
	match n.k {
		.local {
			if n.slot == slot && w.seen {
				w.bad = true
			}
		}
		.if_ {
			if n.kids.len < 2 {
				w.bad = true
				return
			}
			w.walk(n.kids[0], site, slot, depth + 1)
			s0 := w.seen
			mut seen_any := s0
			for a in n.kids[1..] {
				w.seen = s0
				w.walk(a, site, slot, depth + 1)
				if w.seen && !s0 {
					// the site is in this arm: no other arm runs after it
					return
				}
				seen_any = seen_any || w.seen
			}
			w.seen = seen_any
		}
		else {
			if w.seen && own_slots_read(n, slot) {
				w.bad = true
				return
			}
			for k in n.kids {
				w.walk(k, site, slot, depth + 1)
			}
			if w.seen && (!isnil(n.fr) || !isnil(n.c.fbody)) && own_reads_slot(n, slot, 0) {
				w.bad = true
			}
		}
	}
}

// loop_reads_once: the body of loop N reads the name at slot S at most once
// on any path — through [?if] arms (one or the other), into the plain pure
// defs gen_call_d inlines (a parameter bound to the name counted as it) —
// never as a [?let] name's value (an alias), never inside a part that
// repeats within the round (a comprehension's clauses past its first
// source or its yield, a fold's step, a nested loop's body, a [?fn] value's
// body). The one read is the round's consumer: a fold whose init it is may
// write the state in place, and nothing reads the name after it.
fn (mut g NGen) loop_reads_once(n &CN, s int) bool {
	mut w := NLo{}
	c := w.count(n.kids[n.kids.len - 1], s, g.ds, 0)
	return w.ok && c <= 1
}

struct NLo {
mut:
	ok bool = true
}

// THE LOOP'S ARRAY IN PLACE (https://github.com/cx-home/cx-private/issues/2120 S1).
// fannkuch-redux's flips hands its [?loop] name $p `[$reversed-prefix $p
// [+ $first 1]]` every round: a join of the reversed prefix and the rest,
// generated as a new array (16 + 8n bytes), the prefix copied backwards and
// the rest by memcpy, the loop's carry copying it out and back past every
// release — 49 % of the port's gap to the twin, which reverses the prefix
// where it lies. The name's next value is a rearrangement of the name itself
// (the join's pieces all slices of it, a piece maybe reversed) and nothing
// else holds the old value: its other reads in the round are items and its
// length, read before the join. So the first rearrangement makes the loop's
// own array (the join as before: the caller's array is never written), and
// every later one moves the items in it — a reversed piece that keeps its
// place is a two-ended swap, a piece that keeps its place no code, a prefix
// rotated by a short piece a save and a move. Whether the pieces are such
// is read at the turn: the same array, each piece starting where the one
// before ended (a rotation: the two first pieces swapped), and the last
// running to the array's end — one length test a turn; a turn that fails
// it runs the join as before, and its new array is the loop's own again.

// native_loop_inplace_on: CX_NATIVE_LOOP_INPLACE=0 generates every join of
// a loop name as a new array, the path before (read when a unit is generated)
const native_loop_inplace_on = os.getenv('CX_NATIVE_LOOP_INPLACE') != '0'

// native_loop_inplace_stack: a short start (native_loop_inplace_words items)
// is copied to a stack block at the loop's entry, and a loop whose names are
// all numbers or arrays in place takes no mark (CX_NATIVE_LOOP_INPLACE=arena:
// the first copy is the join as before, under the loop's mark)
const native_loop_inplace_stack = os.getenv('CX_NATIVE_LOOP_INPLACE') != 'arena'
const native_loop_inplace_words = 64

// native_join_open_on: a join of slices tests the pieces' ranges once and
// copies a piece under native_join_open_words items by a word loop
// (cx-private#2120 S2: rotate's three memcpy calls of a few words each;
// CX_NATIVE_JOIN_OPEN=0: a test per piece and memcpy, the path before;
// read when a unit is generated)
const native_join_open_on = os.getenv('CX_NATIVE_JOIN_OPEN') != '0'
const native_join_open_words = 32

// lip_target: the builtin a call N names, as the call_d arm reads it — a
// registered builtin, a forwarder's target, or a pure builtin the scope binds
// no def for ('' : none of these)
fn lip_target(n &CN, ds &Scope) string {
	if isnil(n) || n.k != .call_d || n.cxf || isnil(ds) || n.c.keys.len > 0 || n.name in ds.bindings {
		return ''
	}
	clp := scope_closure_ptr(ds, n.name)
	if isnil(clp) {
		return if n.name.contains(':') { '' } else { n.name }
	}
	cl := *clp
	if cl.declared_impure || cl.has_effects || cl.is_idempotent || cl.is_memo
		|| cl.captured_len() > 0 || cl.params.len != n.kids.len || cl.partial_target().len > 0
		|| cl.operator_head() != '' {
		return ''
	}
	tgt := if cl.builtin_name != '' {
		cl.builtin_name
	} else {
		native_forward_target(&cl) or { return '' }
	}
	if cl.builtin_name == '' && n_shadowed(cl.defining_scope, tgt) {
		return ''
	}
	return tgt
}

// loop_inplace: loop N's name I is rearranged in place (above) — every
// [continue] of N gives it a join of slices of itself (directly, or as the
// body of a plain pure def gen_call_d inlines, its parameter bound to the
// name) or the name itself, and every other read of the name in the round
// is an item read ([$array:get]) or its length, never in a [continue] value
// after I's — or the argument of a plain pure def's call that is not
// inlined, whose answer then holds no array (lip_safe_answer, read where
// the call is generated: an answer that may hold it turns the flag to 0,
// so the next join is the join as before). Answers the joins' item
// sequences and those calls.
fn (mut g NGen) loop_inplace(n &CN, i int) ?NLip {
	mut conts := []&CN{}
	cn_conts(n.kids[n.kids.len - 1], mut conts)
	if conts.len == 0 {
		return none
	}
	mut noinl := g.inl.clone()
	noinl << g.root
	mut w := NLip{
		cont:  i
		noinl: noinl
	}
	w.walk(n.kids[n.kids.len - 1], n.slots[i], g.ds, 0, 0)
	if !w.ok || w.joins.len == 0 {
		if native_trace {
			native_tr('cx-native: loop in-place refused: name ${i + 1} (${if w.ok { 'no join' } else { w.why }})')
		}
		return none
	}
	if native_trace {
		native_tr('cx-native: loop in-place: name ${i + 1}, ${w.joins.len} join(s), ${w.calls.len} call(s) read')
	}
	return w
}

struct NLip {
mut:
	ok    bool = true
	cont  int
	joins []voidptr
	calls []voidptr
	// noinl: the defs gen_call_d calls rather than inlines here — the unit's
	// own (a recursion: gen_self_call) and those being inlined around it
	noinl []voidptr
	why   string
	at    string
}

// no: the proof refuses (WHY: the place, for the generation trace)
fn (mut w NLip) no(why string) {
	if w.ok {
		w.why = why
	}
	w.ok = false
}

// inl: the plain pure def a call N names when it is inlined here (lo_inlined,
// never a def of noinl)
fn (w &NLip) inl(n &CN, ds &Scope) ?&Closure {
	clp := lo_inlined(n, ds) or { return none }
	cl := *clp
	if voidptr(cl.compiled()) in w.noinl {
		return none
	}
	return clp
}

// lip_join_seq: N is a join call, or a plain pure def's call (inlined)
// whose body is one — its answer the join's new array, held by nothing else
fn lip_join_seq(n &CN, ds &Scope, depth int) ?voidptr {
	if isnil(n) || depth > 4 {
		return none
	}
	if (n.k == .call_b && n.name == 'arr-join') || lip_target(n, ds) == 'arr-join' {
		if n.kids.len == 1 {
			return voidptr(n.kids[0])
		}
		return none
	}
	clp := lo_inlined(n, ds) or { return none }
	cl := *clp
	return lip_join_seq(cl.compiled().root, cl.defining_scope, depth + 1)
}

// lip_safe_answer: a call's answer of shape T holds no array — a number, a
// bool, a string, or a record of such
fn lip_safe_answer(t &NTy) bool {
	if t.k in [.i64_, .f64_, .bool_, .str] {
		return true
	}
	if t.k == .rec && t.fts.len > 0 {
		for ft in t.fts {
			if !ft.scalar() {
				return false
			}
		}
		return true
	}
	return false
}

// walk: every read of SLOT under N is one loop_inplace allows (INNER: the
// loops N sits in inside the loop read)
fn (mut w NLip) walk(n &CN, slot int, ds &Scope, depth int, inner int) {
	if !w.ok || isnil(n) {
		return
	}
	if depth > 6 {
		w.no('too deep')
		return
	}
	if n.k != .local {
		w.at = '${n.k} ${n.name}'
	}
	match n.k {
		.local {
			if n.slot == slot {
				// the array itself held elsewhere: refused
				w.no('the array read under ${w.at}')
			}
			return
		}
		.cont {
			if inner > 0 || depth > 0 {
				for kid in n.kids {
					w.walk(kid, slot, ds, depth, inner)
				}
				return
			}
			for j, kid in n.kids {
				if j < w.cont {
					w.walk(kid, slot, ds, depth, inner)
				} else if j == w.cont {
					if kid.k == .local && kid.slot == slot {
						continue
					}
					w.rearr(kid, slot, ds, depth)
				} else {
					// read after the join has moved the items: none at all
					mut lo := NLo{}
					if lo.count(kid, slot, ds, depth) > 0 || !lo.ok {
						w.no('read in a [continue] value after the join')
						return
					}
				}
			}
			return
		}
		.loop_ {
			for q in 0 .. n.slots.len {
				w.walk(n.kids[q], slot, ds, depth, inner)
			}
			w.walk(n.kids[n.kids.len - 1], slot, ds, depth, inner + 1)
			return
		}
		.call_b {
			if n.name in ['count', 'arr-size', 'arr-get', 'nth', 'first', 'last'] && n.kids.len >= 1
				&& n.kids[0].k == .local && n.kids[0].slot == slot {
				// the length or an item ([\$count \$p]): a value read now
				for kid in n.kids[1..] {
					w.walk(kid, slot, ds, depth, inner)
				}
				return
			}
		}
		.call_d {
			tgt := lip_target(n, ds)
			if tgt in ['arr-get', 'arr-size', 'count'] && n.kids.len >= 1
				&& n.kids[0].k == .local && n.kids[0].slot == slot {
				// an item or the length: a number read now
				for kid in n.kids[1..] {
					w.walk(kid, slot, ds, depth, inner)
				}
				return
			}
			if clp := w.inl(n, ds) {
				cl := *clp
				for q, kid in n.kids {
					if kid.k == .local && kid.slot == slot {
						// the callee's reads of its parameter are the name's
						w.walk(cl.compiled().root, q, cl.defining_scope, depth + 1, inner)
					} else {
						w.walk(kid, slot, ds, depth, inner)
					}
				}
				return
			}
			if !isnil(ds) && n.c.keys.len == 0 && n.name !in ds.bindings {
				clp := scope_closure_ptr(ds, n.name)
				if !isnil(clp) {
					cl := *clp
					// never a forwarder (array:reverse, array:subarray: a
					// slice read outside the [continue] value's join refuses)
					if !cl.declared_impure && !cl.has_effects && !cl.is_idempotent && !cl.is_memo
						&& cl.builtin_name == '' && cl.captured_len() == 0
						&& (native_forward_target(&cl) or { '' }) == '' {
						// a plain pure def called (a recursion: tally's own
						// call) — its answer is read where it is generated
						mut raw := false
						for kid in n.kids {
							if kid.k == .local && kid.slot == slot {
								raw = true
							} else {
								w.walk(kid, slot, ds, depth, inner)
							}
						}
						if raw {
							w.calls << voidptr(n)
						}
						return
					}
				}
			}
		}
		else {}
	}
	for kid in n.kids {
		w.walk(kid, slot, ds, depth, inner)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			w.walk(st.expr, slot, ds, depth, inner + 1)
			w.walk(st.skip, slot, ds, depth, inner + 1)
			w.walk(st.chunk, slot, ds, depth, inner + 1)
		}
		w.walk(n.fr.yield, slot, ds, depth, inner + 1)
	}
	if !isnil(n.c.fbody) {
		w.walk(n.c.fbody, slot, ds, depth, inner + 1)
	}
}

// rearr: C (a [continue] value) is a join of slices of the name at SLOT, or
// a plain pure def's call whose body is one over the parameter bound to it
fn (mut w NLip) rearr(c &CN, slot int, ds &Scope, depth int) {
	if isnil(c) {
		w.no('no [continue] value')
		return
	}
	if !w.ok || depth > 6 || c.k !in [.call_d, .call_b] {
		w.no('[continue] value ${c.k} ${c.name} is no join')
		return
	}
	if (c.k == .call_b && c.name == 'arr-join') || lip_target(c, ds) == 'arr-join' {
		if c.kids.len != 1 || c.kids[0].k != .seq || c.kids[0].c.kinds.len > 0
			|| c.kids[0].kids.len < 2 {
			w.no('join not of a literal sequence')
			return
		}
		for it in c.kids[0].kids {
			mut base := it
			if lip_target(it, ds) == 'arr-reverse' && it.kids.len == 1 {
				base = it.kids[0]
			}
			if lip_target(base, ds) != 'arr-subarray' || base.kids.len != 3
				|| base.kids[0].k != .local || base.kids[0].slot != slot {
				w.no('a join piece not a slice of the name')
				return
			}
			w.walk(base.kids[1], slot, ds, depth, 0)
			w.walk(base.kids[2], slot, ds, depth, 0)
		}
		w.joins << voidptr(c.kids[0])
		return
	}
	clp := w.inl(c, ds) or {
		w.no('[continue] value ${c.name} not inlined')
		return
	}
	cl := *clp
	mut ps := -1
	for q, kid in c.kids {
		if kid.k == .local && kid.slot == slot {
			if ps >= 0 {
				w.no('the name passed twice')
				return
			}
			ps = q
		} else {
			w.walk(kid, slot, ds, depth, 0)
		}
	}
	if ps < 0 {
		w.no('[continue] value ${c.name} not over the name')
		return
	}
	w.rearr(cl.compiled().root, ps, cl.defining_scope, depth + 1)
}

// The item bound and the last turn (https://github.com/cx-home/cx-private/issues/2120
// S6 + S7, addendum 3). An in-place loop of S1 only rearranges its array:
// the array holds the same items every turn. If every item is below the
// array's count when the loop takes its buffer, it is so every later turn —
// so for a loop of flips' shape (lip_flips: an array name and a count; the
// round reads the first item, ends on 0 answering the count, else reverses
// the first first + 1 items and adds 1 to the count) the turn needs no range
// test, no cut and no overflow test on first + 1. The bound is proved once,
// folded into the stack-start copy (and a pass over an own start); a start
// that fails it runs the generated loop as before for the whole loop.
// CX_NATIVE_LOOP_BOUND=0: no bound, the loop as before.
const native_loop_bound_on = os.getenv('CX_NATIVE_LOOP_BOUND') != '0'

// native_loop_last_on: the loop's answer (the count) holds no array, so the
// exit test is read through the rearrangement — after a reversal of the
// first first + 1 items the new first item is the old item at first + 1 —
// and the last reversal, which nothing reads, is not done (S7).
// CX_NATIVE_LOOP_LAST=0: every reversal is done.
const native_loop_last_on = os.getenv('CX_NATIVE_LOOP_LAST') != '0'

// NFj: a fresh join's allocation line in b — AT its place (-1: none), LINE
// its text, LEN the padded length a rewrite may fill; R / TOT its array and
// count temporaries
struct NFj {
	at   int = -1
	len  int
	line string
	r    string
	tot  string
}

// NFlips: loop names of flips' shape — AP the array's place, CP the count's
struct NFlips {
	ap int
	cp int
}

// lip_is_call: N calls the builtin NAME (call_b by name, or a call_d whose
// target lip_target reads as NAME)
fn lip_is_call(n &CN, ds &Scope, names []string) bool {
	if isnil(n) {
		return false
	}
	return (n.k == .call_b && n.name in names) || lip_target(n, ds) in names
}

// lip_is_local: N reads slot S (SUB: the inlined callee's parameters, each
// bound to the caller's argument node)
fn lip_is_local(n &CN, s int, sub map[int]&CN) bool {
	if isnil(n) || n.k != .local {
		return false
	}
	if a := sub[n.slot] {
		return a.k == .local && a.slot == s
	}
	return sub.len == 0 && n.slot == s
}

// lip_plus1: N is [+ E 1] or [+ 1 E] with E a read of slot S
fn lip_plus1(n &CN, s int, sub map[int]&CN) bool {
	if isnil(n) || n.k != .op || n.name != '+' || n.kids.len != 2 {
		return false
	}
	if lip_is_local(n.kids[0], s, sub) && (cn_lit_int(n.kids[1]) or { 0 }) == 1 {
		return true
	}
	return lip_is_local(n.kids[1], s, sub) && (cn_lit_int(n.kids[0]) or { 0 }) == 1
}

// lip_len_plus1: N (a slice's length or start) is [+ X 1], X the item slot,
// read directly or through the inlined callee's parameter bound to it
// (DELTA 1: N is [+ L 1], L that parameter or [+ X 1] itself)
fn lip_len(n &CN, xs int, sub map[int]&CN, delta int) bool {
	if isnil(n) {
		return false
	}
	if delta == 0 {
		if n.k == .local {
			if a := sub[n.slot] {
				return lip_plus1(a, xs, map[int]&CN{})
			}
			return false
		}
		return lip_plus1(n, xs, sub)
	}
	// [+ L 1] with L the length above
	if n.k != .op || n.name != '+' || n.kids.len != 2 {
		return false
	}
	if (cn_lit_int(n.kids[1]) or { 0 }) == 1 && lip_len(n.kids[0], xs, sub, 0) {
		return true
	}
	return (cn_lit_int(n.kids[0]) or { 0 }) == 1 && lip_len(n.kids[1], xs, sub, 0)
}

// lip_rev_prefix: C is the join [(reverse (subarray P 1 L)), (subarray P
// [+ L 1] [count P])] with L = [+ X 1] — directly, or as the body of a plain
// pure def inlined here (W.inl) over P and L
fn (w &NLip) lip_rev_prefix(c &CN, ps int, xs int, ds &Scope, sub map[int]&CN, depth int) bool {
	if isnil(c) || depth > 2 || c.k !in [.call_d, .call_b] {
		return false
	}
	if lip_is_call(c, ds, ['arr-join']) {
		if c.kids.len != 1 || c.kids[0].k != .seq || c.kids[0].c.kinds.len > 0
			|| c.kids[0].kids.len != 2 {
			return false
		}
		r := c.kids[0].kids[0]
		t := c.kids[0].kids[1]
		if !lip_is_call(r, ds, ['arr-reverse']) || r.kids.len != 1 {
			return false
		}
		a := r.kids[0]
		if !lip_is_call(a, ds, ['arr-subarray']) || a.kids.len != 3
			|| !lip_is_local(a.kids[0], ps, sub) || (cn_lit_int(a.kids[1]) or { 0 }) != 1
			|| !lip_len(a.kids[2], xs, sub, 0) {
			return false
		}
		if !lip_is_call(t, ds, ['arr-subarray']) || t.kids.len != 3
			|| !lip_is_local(t.kids[0], ps, sub) || !lip_len(t.kids[1], xs, sub, 1) {
			return false
		}
		cnt := t.kids[2]
		return lip_is_call(cnt, ds, ['count', 'arr-size']) && cnt.kids.len == 1
			&& lip_is_local(cnt.kids[0], ps, sub)
	}
	if sub.len > 0 {
		return false
	}
	clp := w.inl(c, ds) or { return false }
	cl := *clp
	mut nsub := map[int]&CN{}
	for q, kid in c.kids {
		if kid.k == .local && kid.slot == ps {
			nsub[q] = kid
		} else if lip_plus1(kid, xs, map[int]&CN{}) {
			nsub[q] = kid
		} else {
			return false
		}
	}
	return w.lip_rev_prefix(cl.compiled().root, ps, xs, cl.defining_scope, nsub, depth + 1)
}

// lip_flips: loop N is of flips' shape — two names, an array (in place) and
// an int count; the body [?let [= X [get P 1]] [?if [= X 0] [then [break
// C]] [else [continue (P reversed up to X + 1) [+ C 1]]]]] (either order of
// the names, of = and of +)
fn (mut g NGen) lip_flips(n &CN, types []&NTy) ?NFlips {
	if n.slots.len != 2 || n.kids.len != 3 {
		return none
	}
	mut ap := -1
	mut cp := -1
	for i, t in types {
		if t.k == .arr && t.array {
			ap = i
		} else if t.k == .i64_ {
			cp = i
		}
	}
	if ap < 0 || cp < 0 || ap == cp {
		return none
	}
	ps := n.slots[ap]
	cs := n.slots[cp]
	if (cs + g.soff) in g.lint {
		return none
	}
	b := n.kids[2]
	if isnil(b) || b.k != .let_ || b.slots.len != 1 || b.kids.len != 2 {
		return none
	}
	xs := b.slots[0]
	gt := b.kids[0]
	if !lip_is_call(gt, g.ds, ['arr-get']) || gt.kids.len != 2
		|| !lip_is_local(gt.kids[0], ps, map[int]&CN{}) || (cn_lit_int(gt.kids[1]) or { 0 }) != 1 {
		return none
	}
	f := b.kids[1]
	if isnil(f) || f.k != .if_ || f.kids.len != 3 {
		return none
	}
	cd := f.kids[0]
	if isnil(cd) || cd.k != .op || cd.name != '=' || cd.kids.len != 2 {
		return none
	}
	if !((lip_is_local(cd.kids[0], xs, map[int]&CN{}) && (cn_lit_int(cd.kids[1]) or { 1 }) == 0)
		|| (lip_is_local(cd.kids[1], xs, map[int]&CN{}) && (cn_lit_int(cd.kids[0]) or { 1 }) == 0)) {
		return none
	}
	th := f.kids[1]
	if isnil(th) || th.k != .brk || th.kids.len != 1 || !lip_is_local(th.kids[0], cs, map[int]&CN{}) {
		return none
	}
	el := f.kids[2]
	if isnil(el) || el.k != .cont || el.kids.len != 2 || !lip_plus1(el.kids[cp], cs, map[int]&CN{}) {
		return none
	}
	mut noinl := g.inl.clone()
	noinl << g.root
	w := NLip{
		noinl: noinl
	}
	if !w.lip_rev_prefix(el.kids[ap], ps, xs, g.ds, map[int]&CN{}, 0) {
		return none
	}
	return NFlips{
		ap: ap
		cp: cp
	}
}

// lip_fj_block rewrites fresh join FJ's allocation line in place (its
// padding) to take a stack block SB of the function when its count is at
// most native_loop_inplace_words (S10 part 2) — else the arena as before
fn (mut g NGen) lip_fj_block(fj NFj, sb string) {
	if fj.at < 0 || fj.at + fj.len > g.b.len || !g.b.after(fj.at).starts_with(fj.line) {
		return
	}
	nl := '  if (${fj.tot} <= ${native_loop_inplace_words}) { ${fj.r} = (cxa*)${sb}; ${fj.r}->d = ${sb} + 2; } else { ${fj.r} = cxn_arr(ctx, ${fj.tot}); if (!${fj.r}) return 1; } /* cxn join-slices */ /* cxn join-slices: stack block */'
	if nl.len > fj.len {
		return
	}
	g.tdecl << '  uint64_t ${sb}[${native_loop_inplace_words + 2}];'
	text := nl + ' '.repeat(fj.len - nl.len)
	unsafe {
		mut bp := &u8(g.b.data)
		for q in 0 .. text.len {
			bp[fj.at + q] = text[q]
		}
	}
}

// lip_res: N read through the inlined callee's parameters (SUB) — the
// caller's argument node for a parameter, N itself outside a callee
fn lip_res(n &CN, sub map[int]&CN) &CN {
	if !isnil(n) && n.k == .local && sub.len > 0 {
		if a := sub[n.slot] {
			return a
		}
	}
	return n
}

// lip_is_one: N (through SUB) is the literal 1
fn lip_is_one(n &CN, sub map[int]&CN) bool {
	return (cn_lit_int(lip_res(n, sub)) or { 0 }) == 1
}

// lip_rot1: C rotates the first K items of the name at PS left by one —
// [join ([subarray P [+ D 1] [- K D]], [subarray P 1 D], [subarray P
// [+ K 1] [count P]])] with D = 1, directly or as the body of a plain pure
// def inlined here over P, K and D (rotate's shape) — answers K's node in
// the loop's frame
fn (w &NLip) lip_rot1(c &CN, ps int, ds &Scope, sub map[int]&CN, depth int) ?&CN {
	if isnil(c) || depth > 2 || c.k !in [.call_d, .call_b] {
		return none
	}
	if lip_is_call(c, ds, ['arr-join']) {
		if c.kids.len != 1 || c.kids[0].k != .seq || c.kids[0].c.kinds.len > 0
			|| c.kids[0].kids.len != 3 {
			return none
		}
		a := c.kids[0].kids[0]
		b := c.kids[0].kids[1]
		e := c.kids[0].kids[2]
		for x in [a, b, e] {
			if !lip_is_call(x, ds, ['arr-subarray']) || x.kids.len != 3
				|| !lip_is_local(x.kids[0], ps, sub) {
				return none
			}
		}
		// a: [+ D 1] / [- K D]
		a1 := a.kids[1]
		if isnil(a1) || a1.k != .op || a1.name != '+' || a1.kids.len != 2
			|| !lip_is_one(a1.kids[0], sub) || !lip_is_one(a1.kids[1], sub) {
			return none
		}
		a2 := a.kids[2]
		if isnil(a2) || a2.k != .op || a2.name != '-' || a2.kids.len != 2
			|| !lip_is_one(a2.kids[1], sub) {
			return none
		}
		kn := lip_res(a2.kids[0], sub)
		if isnil(kn) || kn.k != .local {
			return none
		}
		// b: 1 / D
		if !lip_is_one(b.kids[1], sub) || !lip_is_one(b.kids[2], sub) {
			return none
		}
		// e: [+ K 1] / [count P]
		e1 := e.kids[1]
		if isnil(e1) || e1.k != .op || e1.name != '+' || e1.kids.len != 2 {
			return none
		}
		mut ek := lip_res(e1.kids[0], sub)
		mut eo := e1.kids[1]
		if !lip_is_one(eo, sub) {
			ek = lip_res(e1.kids[1], sub)
			eo = e1.kids[0]
		}
		if !lip_is_one(eo, sub) || isnil(ek) || ek.k != .local || ek.slot != kn.slot {
			return none
		}
		cnt := e.kids[2]
		if !lip_is_call(cnt, ds, ['count', 'arr-size']) || cnt.kids.len != 1
			|| !lip_is_local(cnt.kids[0], ps, sub) {
			return none
		}
		return kn
	}
	if sub.len > 0 {
		return none
	}
	clp := w.inl(c, ds) or { return none }
	cl := *clp
	mut nsub := map[int]&CN{}
	for q, kid in c.kids {
		if (kid.k == .local) || (cn_lit_int(kid) or { 0 }) == 1 {
			nsub[q] = kid
		} else {
			return none
		}
	}
	return w.lip_rot1(cl.compiled().root, ps, cl.defining_scope, nsub, depth + 1)
}

// The carried rotation of a counted [?for] (https://github.com/cx-home/cx-private/issues/2120
// S11b, piece P10). fannkuch-redux's pre-issue tally walks a node's children
// as [?for [in $d [$range 0 [- $k 1]]] [yield [$tally [$rotate $p $k $d] …]]]:
// each turn a fresh rotation of p by d — a join of three slices in the arena.
// When the rotation's array P and count K are names the comprehension never
// binds, D is its counted variable, and the rotation is the argument of a
// recursion whose answer holds no array (native_flat_answer: the call keeps
// nothing; a callee never writes an argument's items), turn d's array is turn
// d - 1's rotated left by one over its first K items. The native code keeps
// it in a stack block of the function (rcb<k>, count <= 64): where a turn
// follows the last of the same loop run (the epoch rcf<for> the loop counts up
// at each run, the same P and K, d one past the last) it moves the K items by
// one; else it writes P rotated by d into the block (the first turn of a run,
// or a d that does not follow). A count past 64, K outside 1 .. count or d
// outside 0 .. K - 1 takes the join as before.
// CX_NATIVE_ROTATE_CARRY=0: the join as before.
const native_rotate_carry_on = os.getenv('CX_NATIVE_ROTATE_CARRY') != '0'

// NRFor: a counted [?for]'s variable — its comprehension F, the generator's
// step SI and the epoch EP (a C variable the loop counts up at each run)
struct NRFor {
	f  &CFor = unsafe { nil }
	si int
	ep string
	// S11c-1: the hoisted carry — the stack block HSB holds P (slot HP)
	// rotated by the variable, rotated by one at each turn's head over the
	// count (slot HK); '' when the loop carries per turn (gen_rot_carry)
	hsb string
	hp  int = -1
	hk  int = -1
}

// NRHq: a hoist request for the comprehension F (gen_for_hoisted): the
// array's and the count's slots and the stack block
struct NRHq {
	f  voidptr
	p  int = -1
	k  int = -1
	sb string
}

// NRotd: the parameter places of a rotation def's array, count and distance
struct NRotd {
	p int
	k int
	d int
}

// rc_open registers slot S, the variable of F's counted generator SI, while
// its body is generated — and counts up the epoch EP before the loop opens —
// when the comprehension after the generator holds a call reading S
// (rc_reads_call); else nothing
fn (mut g NGen) rc_open(f &CFor, si int, s int, ep string) bool {
	if !native_rotate_carry_on || isnil(f) || voidptr(f) == g.rhz_off {
		return false
	}
	if g.rhq.f == voidptr(f) && si == 0 {
		// S11c-1: the block was written before the loop (the rotation by 0);
		// each turn's head rotates it by one (rc_turn) — no epoch, no guard
		g.rfor[s + g.soff] = NRFor{
			f:   unsafe { f }
			si:  si
			hsb: g.rhq.sb
			hp:  g.rhq.p
			hk:  g.rhq.k
		}
		g.rhq = NRHq{}
		return true
	}
	mut hit := rc_reads_call(f.yield, s, 0)
	for q in si + 1 .. f.steps.len {
		hit = hit || rc_reads_call(f.steps[q].expr, s, 0)
	}
	if !hit {
		return false
	}
	g.tdecl << '  uint64_t ${ep} = 0;'
	g.b.writeln('  ${ep}++; /* cxn rotate carry: for */')
	g.rfor[s + g.soff] = NRFor{
		f:  unsafe { f }
		si: si
		ep: ep
	}
	return false
}

// rc_turn: the head of a hoisted carry's turn IV (rc_open answered true for
// slot S): a turn past the first rotates the block's first K items left by one
fn (mut g NGen) rc_turn(s int, iv string) {
	rf := g.rfor[s + g.soff] or { return }
	if rf.hsb == '' {
		return
	}
	kt := g.sty(rf.hk) or { return }
	kv := g.read_slot(rf.hk, kt)
	g.b.writeln('  if (${iv} > 0) { uint64_t* q_ = ${rf.hsb} + 2; int64_t k_ = ${kv}; uint64_t x_ = q_[0]; for (int64_t j_ = 1; j_ < k_; j_++) q_[j_ - 1] = q_[j_]; q_[k_ - 1] = x_; } /* cxn rotate carry: hoisted turn */')
}

// rc_hoist_shape: F is [?for [in $d [$range 0 [- $k 1]]] …] (one generator,
// no take) whose comprehension hands a self call [$rotate $p $k $d]
// (lip_rotd) with p and k names the comprehension never binds — d runs
// 0 .. k - 1 by one, so turn d's array is turn d - 1's rotated left by one
// over its first k items and turn 0's is p itself: the hoist request
// (gen_for_hoisted); none otherwise (cx-private#2120 S11c-1)
fn (mut g NGen) rc_hoist_shape(f &CFor) ?NRHq {
	if isnil(f) || f.steps.len != 1 || f.take >= 0 || f.ptake >= 0 || isnil(f.yield)
		|| isnil(g.self_rt) || native_flat_answer(g.self_rt) < 0 || voidptr(f) == g.keepf
		|| voidptr(f) == g.fsink || voidptr(f) == g.csink
		|| (!isnil(g.mapfor) && voidptr(f) == g.mapfor) {
		return none
	}
	st := f.steps[0]
	if st.kind != .gen || !isnil(st.skip) || !isnil(st.chunk) || st.slots.len != 1
		|| isnil(st.expr) {
		return none
	}
	e := st.expr
	if e.k != .call_b || e.name != 'range' || e.kids.len != 2 || n_shadowed(g.ds, 'range') {
		return none
	}
	if (cn_lit_int(e.kids[0]) or { -1 }) != 0 {
		return none
	}
	h := e.kids[1]
	if isnil(h) || h.k != .op || h.name != '-' || h.kids.len != 2 || isnil(h.kids[0])
		|| h.kids[0].k != .local || (cn_lit_int(h.kids[1]) or { 0 }) != 1 {
		return none
	}
	ks := h.kids[0].slot
	ds := st.slots[0]
	mut bound := []int{}
	bound << st.slots
	cn_slots_bound(f.yield, mut bound)
	if ks in bound {
		return none
	}
	mut noinl := g.inl.clone()
	noinl << g.root
	w := NLip{
		noinl: noinl
	}
	ps := g.rc_hoist_find(&w, f.yield, ds, ks, bound, 0)
	if ps < 0 {
		return none
	}
	pt := g.sty(ps) or { return none }
	kt := g.sty(ks) or { return none }
	if pt.k != .arr || !pt.array || kt.k != .i64_ || (ps + g.soff) in g.loop_inpl {
		return none
	}
	return NRHq{
		f: voidptr(f)
		p: ps
		k: ks
	}
}

// rc_hoist_find: the slot of P in a def call under N one of whose arguments
// is [$rotate P K D] (lip_rotd) — D the slot DS, K the slot KS, P a name
// not in BOUND; -1 when none
fn (mut g NGen) rc_hoist_find(w &NLip, n &CN, ds int, ks int, bound []int, depth int) int {
	if isnil(n) || depth > 24 {
		return -1
	}
	if n.k == .call_d {
		for kid in n.kids {
			if isnil(kid) || kid.k != .call_d || kid.kids.len < 3 {
				continue
			}
			rd := w.lip_rotd(kid, g.ds) or { continue }
			pn := kid.kids[rd.p]
			kn := kid.kids[rd.k]
			dn := kid.kids[rd.d]
			if isnil(pn) || isnil(kn) || isnil(dn) || pn.k != .local || kn.k != .local
				|| dn.k != .local {
				continue
			}
			if dn.slot == ds && kn.slot == ks && pn.slot != ds && pn.slot != ks
				&& pn.slot !in bound {
				return pn.slot
			}
		}
	}
	for k in n.kids {
		r := g.rc_hoist_find(w, k, ds, ks, bound, depth + 1)
		if r >= 0 {
			return r
		}
	}
	return -1
}

// gen_for_hoisted generates F (rc_hoist_shape: HQ) twice behind one check
// before the loop — `1 <= k <= count p <= 64`: p copied once into a stack
// block, each turn past the first rotating it left by one at its head and
// the self call handed the block (no per-turn guard, no bookkeeping, no join
// arm in the turn); the check false: the loop as before, its rotations the
// joins. Both arms write one answer. none (nothing written) when the first
// arm never took the block or the arms disagree (cx-private#2120 S11c-1)
fn (mut g NGen) gen_for_hoisted(f &CFor, hq NRHq) ?(string, &NTy) {
	pt := g.sty(hq.p) or { return none }
	kt := g.sty(hq.k) or { return none }
	sn := g.snap()
	sink0, rsink0, rfold0 := g.sink, g.rsink, g.rfold
	sunk0 := g.sunk
	rq0, ru0, off0 := g.rhq, g.rhq_used, g.rhz_off
	// a fused fold's done flag: both arms fold, or neither is kept
	mut rfd := g.rfold
	done0 := !isnil(rfd) && rfd.done
	g.fid++
	k := g.fid
	sb := 'rcb${k}'
	rh := 'rch${k}'
	pv := g.read_slot(hq.p, pt)
	kv := g.read_slot(hq.k, kt)
	g.b.writeln('  /* cxn rotate carry: entry */ { cxa* p_ = (cxa*)${pv}; int64_t k_ = ${kv}, n_ = p_->n;')
	g.b.writeln('  ${rh} = k_ >= 1 && k_ <= n_ && n_ <= ${native_loop_inplace_words};')
	g.b.writeln('  if (${rh}) { cxa* c_ = (cxa*)${sb}; c_->n = n_; c_->d = ${sb} + 2; for (int64_t j_ = 0; j_ < n_; j_++) ${sb}[2 + j_] = p_->d[j_]; } }')
	g.b.writeln('  if (${rh}) {')
	g.rhq = NRHq{
		f:  hq.f
		p:  hq.p
		k:  hq.k
		sb: sb
	}
	g.rhq_used = 0
	v1, t1 := g.gen_for(f)
	used := g.rhq_used > 0
	sunk1 := g.sunk
	done1 := !isnil(rfd) && rfd.done
	g.rhq, g.rhq_used = rq0, ru0
	if !isnil(rfd) {
		rfd.done = done0
	}
	if !g.ok || !used || t1.k == .never {
		g.undo(sn)
		g.sink, g.rsink, g.rfold, g.sunk = sink0, rsink0, rfold0, sunk0
		return none
	}
	r := g.t(t1)
	g.b.writeln('  ${r} = ${v1};')
	g.b.writeln('  } /* cxn rotate carry: entry end */ else {')
	g.sink, g.rsink, g.rfold, g.sunk = sink0, rsink0, rfold0, sunk0
	g.rhz_off = voidptr(f)
	v2, t2 := g.gen_for(f)
	g.rhz_off = off0
	done2 := !isnil(rfd) && rfd.done
	if !g.ok || t2.k != t1.k || ctype(t2) != ctype(t1) || !ty_eq(t1, t2) || g.sunk != sunk1
		|| done2 != done1 {
		if !isnil(rfd) {
			rfd.done = done0
		}
		g.undo(sn)
		g.sink, g.rsink, g.rfold, g.sunk = sink0, rsink0, rfold0, sunk0
		return none
	}
	g.b.writeln('  ${r} = ${v2};')
	g.b.writeln('  }')
	g.tdecl << '  uint64_t ${sb}[${native_loop_inplace_words + 2}]; int ${rh} = 0;'
	if native_trace {
		native_tr('cx-native: rotate carry: a counted loop checks its carry once before it')
	}
	return r, t1
}

// rc_reads_call: N holds a def call one of whose arguments reads slot S
fn rc_reads_call(n &CN, s int, depth int) bool {
	if isnil(n) || depth > 24 {
		return false
	}
	if n.k == .call_d && n.kids.any(!isnil(it) && it.k == .local && it.slot == s) {
		return true
	}
	for k in n.kids {
		if rc_reads_call(k, s, depth + 1) {
			return true
		}
	}
	if !isnil(n.c.fbody) && rc_reads_call(n.c.fbody, s, depth + 1) {
		return true
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if rc_reads_call(st.expr, s, depth + 1) {
				return true
			}
		}
		return rc_reads_call(n.fr.yield, s, depth + 1)
	}
	return false
}

// rc_plus1: N is [+ A 1] or [+ 1 A], A a read of slot S
fn rc_plus1(n &CN, s int) bool {
	return lip_plus1(n, s, map[int]&CN{})
}

// lip_rotd: C calls a plain pure def (inlined here) whose body is rotate's
// shape over three distinct parameters P, K and D — [join ([subarray P
// [+ D 1] [- K D]], [subarray P 1 D], [subarray P [+ K 1] [count P]])] —
// answers their places
fn (w &NLip) lip_rotd(c &CN, ds &Scope) ?NRotd {
	if isnil(c) || c.k != .call_d {
		return none
	}
	clp := w.inl(c, ds) or { return none }
	cl := *clp
	cd := cl.compiled()
	if isnil(cd) || isnil(cd.root) || cd.nparam != c.kids.len {
		return none
	}
	r := cd.root
	cds := cl.defining_scope
	if !lip_is_call(r, cds, ['arr-join']) || r.kids.len != 1 || r.kids[0].k != .seq
		|| r.kids[0].c.kinds.len > 0 || r.kids[0].kids.len != 3 {
		return none
	}
	a := r.kids[0].kids[0]
	b := r.kids[0].kids[1]
	e := r.kids[0].kids[2]
	for x in [a, b, e] {
		if !lip_is_call(x, cds, ['arr-subarray']) || x.kids.len != 3 || isnil(x.kids[0])
			|| x.kids[0].k != .local {
			return none
		}
	}
	ps := a.kids[0].slot
	if b.kids[0].slot != ps || e.kids[0].slot != ps {
		return none
	}
	// b: [subarray P 1 D]
	if (cn_lit_int(b.kids[1]) or { 0 }) != 1 || isnil(b.kids[2]) || b.kids[2].k != .local {
		return none
	}
	dsl := b.kids[2].slot
	// a: [+ D 1] / [- K D]
	a2 := a.kids[2]
	if !rc_plus1(a.kids[1], dsl) || isnil(a2) || a2.k != .op || a2.name != '-' || a2.kids.len != 2
		|| isnil(a2.kids[0]) || a2.kids[0].k != .local || isnil(a2.kids[1])
		|| a2.kids[1].k != .local || a2.kids[1].slot != dsl {
		return none
	}
	ks := a2.kids[0].slot
	// e: [+ K 1] / [count P]
	cnt := e.kids[2]
	if !rc_plus1(e.kids[1], ks) || !lip_is_call(cnt, cds, ['count', 'arr-size']) || cnt.kids.len != 1
		|| isnil(cnt.kids[0]) || cnt.kids[0].k != .local || cnt.kids[0].slot != ps {
		return none
	}
	if ps == ks || ps == dsl || ks == dsl || ps >= cd.nparam || ks >= cd.nparam || dsl >= cd.nparam {
		return none
	}
	return NRotd{
		p: ps
		k: ks
		d: dsl
	}
}

// gen_self_arg generates a self call's argument KID: a rotation by a counted
// [?for]'s variable is carried across the turns (gen_rot_carry), any other
// argument as it is
fn (mut g NGen) gen_self_arg(kid &CN) (string, &NTy) {
	if native_rotate_carry_on && !isnil(kid) && kid.k == .call_d && g.rfor.len > 0
		&& native_flat_answer(g.self_rt) >= 0 {
		v, t := g.gen_rot_carry(kid) or { return g.gen(kid) }
		return v, t
	}
	return g.gen(kid)
}

// gen_rot_carry: KID rotates an array name by a counted [?for]'s variable
// (lip_rotd; the array and the count names the comprehension never binds) —
// the carried arm, its join as before behind it; none when KID is not so
fn (mut g NGen) gen_rot_carry(kid &CN) ?(string, &NTy) {
	mut noinl := g.inl.clone()
	noinl << g.root
	w := NLip{
		noinl: noinl
	}
	rd := w.lip_rotd(kid, g.ds) or { return none }
	pn := kid.kids[rd.p]
	kn := kid.kids[rd.k]
	dn := kid.kids[rd.d]
	for x in [pn, kn, dn] {
		if isnil(x) || x.k != .local {
			return none
		}
	}
	rf := g.rfor[dn.slot + g.soff] or { return none }
	if pn.slot == dn.slot || kn.slot == dn.slot || (pn.slot + g.soff) in g.loop_inpl {
		return none
	}
	if rf.hsb != '' {
		// S11c-1: the block the loop's head rotated — P rotated by d
		if pn.slot != rf.hp || kn.slot != rf.hk {
			return none
		}
		hpt := g.sty(pn.slot) or { return none }
		if hpt.k != .arr || !hpt.array {
			return none
		}
		g.rhq_used++
		hr := g.t(hpt)
		g.b.writeln('  ${hr} = (void*)${rf.hsb}; /* cxn rotate carry: hoisted */')
		if native_trace {
			native_tr('cx-native: rotate carry: ${kid.name} by a counted variable, checked once before the loop')
		}
		return hr, hpt
	}
	// the array and the count are the same every turn: names bound outside
	// the comprehension
	mut bound := []int{}
	for q in rf.si .. rf.f.steps.len {
		bound << rf.f.steps[q].slots
		cn_slots_bound(rf.f.steps[q].expr, mut bound)
	}
	cn_slots_bound(rf.f.yield, mut bound)
	if pn.slot in bound || kn.slot in bound {
		return none
	}
	pt := g.sty(pn.slot) or { return none }
	kt := g.sty(kn.slot) or { return none }
	dt := g.sty(dn.slot) or { return none }
	if pt.k != .arr || !pt.array || kt.k != .i64_ || dt.k != .i64_ {
		return none
	}
	sn := g.snap()
	g.fid++
	k := g.fid
	sb := 'rcb${k}'
	pv := g.read_slot(pn.slot, pt)
	kv := g.read_slot(kn.slot, kt)
	dv := g.read_slot(dn.slot, dt)
	rv := 'rcv${k}'
	ok := 'rco${k}'
	g.b.writeln('  /* cxn rotate carry */ { cxa* p_ = (cxa*)${pv}; int64_t k_ = ${kv}, d_ = ${dv}, n_ = p_->n;')
	g.b.writeln('  ${ok} = 0; if (k_ >= 1 && k_ <= n_ && n_ <= ${native_loop_inplace_words} && d_ >= 0 && d_ < k_) {')
	g.b.writeln('    cxa* c_ = (cxa*)${sb}; uint64_t* q_ = ${sb} + 2; c_->n = n_; c_->d = q_;')
	g.b.writeln('    if (rce${k} == ${rf.ep} && rcp${k} == (void*)p_ && rck${k} == k_ && rcd${k} + 1 == d_) { /* cxn rotate carry: turn */')
	g.b.writeln('      uint64_t x_ = q_[0]; for (int64_t j_ = 1; j_ < k_; j_++) q_[j_ - 1] = q_[j_]; q_[k_ - 1] = x_;')
	g.b.writeln('    } else { /* cxn rotate carry: copy */')
	g.b.writeln('      const uint64_t* s_ = p_->d; int64_t o_ = 0;')
	g.b.writeln('      for (int64_t j_ = d_; j_ < k_; j_++) q_[o_++] = s_[j_];')
	g.b.writeln('      for (int64_t j_ = 0; j_ < d_; j_++) q_[o_++] = s_[j_];')
	g.b.writeln('      for (int64_t j_ = k_; j_ < n_; j_++) q_[o_++] = s_[j_];')
	g.b.writeln('      rce${k} = ${rf.ep}; rcp${k} = (void*)p_; rck${k} = k_;')
	g.b.writeln('    }')
	g.b.writeln('    rcd${k} = d_; ${rv} = (void*)c_; ${ok} = 1;')
	g.b.writeln('  } }')
	g.b.writeln('  if (!${ok}) { /* cxn rotate carry: join */')
	v, t := g.gen(kid)
	if !g.ok || t.k != .arr || !t.array {
		g.undo(sn)
		return none
	}
	g.b.writeln('  ${rv} = (void*)${v};')
	g.b.writeln('  } /* cxn rotate carry end */')
	g.tdecl << '  uint64_t ${sb}[${native_loop_inplace_words + 2}]; void* ${rv} = 0; int ${ok} = 0; uint64_t rce${k} = 0; void* rcp${k} = 0; int64_t rck${k} = 0, rcd${k} = -2;'
	r := g.t(t)
	g.b.writeln('  ${r} = ${rv};')
	if native_trace {
		native_tr('cx-native: rotate carry: ${kid.name} by a counted variable')
	}
	return r, t
}

// count: the most reads of SLOT on any path through N (ok false: a read
// the proof refuses)
fn (mut w NLo) count(n &CN, slot int, ds &Scope, depth int) int {
	if !w.ok || isnil(n) || slot < 0 {
		return 0
	}
	if depth > 6 {
		w.ok = false
		return 0
	}
	match n.k {
		.local {
			return if n.slot == slot { 1 } else { 0 }
		}
		.if_ {
			if n.kids.len != 3 {
				w.ok = false
				return 0
			}
			c := w.count(n.kids[0], slot, ds, depth)
			a := w.count(n.kids[1], slot, ds, depth)
			b := w.count(n.kids[2], slot, ds, depth)
			return c + if a > b { a } else { b }
		}
		.let_ {
			mut t := 0
			for i in 0 .. n.slots.len {
				if n.kids[i].k == .local && n.kids[i].slot == slot {
					w.ok = false
					return 0
				}
				t += w.count(n.kids[i], slot, ds, depth)
			}
			return t + w.count(n.kids[n.kids.len - 1], slot, ds, depth)
		}
		.loop_ {
			mut t := 0
			for i in 0 .. n.slots.len {
				t += w.count(n.kids[i], slot, ds, depth)
			}
			if w.count(n.kids[n.kids.len - 1], slot, ds, depth) > 0 {
				w.ok = false
			}
			return t
		}
		.reduce, .scan_seq {
			if n.kids.len != 3 {
				w.ok = false
				return 0
			}
			t := w.count(n.kids[0], slot, ds, depth) + w.count(n.kids[1], slot, ds, depth)
			if w.count(n.kids[2], slot, ds, depth) > 0 {
				w.ok = false
			}
			return t
		}
		.call_d {
			mut t := 0
			if clp := lo_inlined(n, ds) {
				cl := *clp
				mut ps := -1
				for i, kid in n.kids {
					if kid.k == .local && kid.slot == slot {
						if ps >= 0 {
							w.ok = false
							return 0
						}
						ps = i
					} else {
						t += w.count(kid, slot, ds, depth)
					}
				}
				if ps >= 0 {
					// the argument's read is the callee's reads of its parameter
					t += w.count(cl.compiled().root, ps, cl.defining_scope, depth + 1)
				}
				return t
			}
			for kid in n.kids {
				t += w.count(kid, slot, ds, depth)
			}
			return t
		}
		else {
			mut t := 0
			for kid in n.kids {
				t += w.count(kid, slot, ds, depth)
			}
			if !isnil(n.fr) {
				for i, st in n.fr.steps {
					if i == 0 {
						t += w.count(st.expr, slot, ds, depth)
					} else if w.count(st.expr, slot, ds, depth) > 0 {
						w.ok = false
					}
					if w.count(st.skip, slot, ds, depth) > 0 || w.count(st.chunk, slot, ds, depth) > 0 {
						w.ok = false
					}
				}
				if w.count(n.fr.yield, slot, ds, depth) > 0 {
					w.ok = false
				}
			}
			if !isnil(n.c.fbody) && w.count(n.c.fbody, slot, ds, depth) > 0 {
				w.ok = false
			}
			return t
		}
	}
}

// sig_poll (cx-private#2051, the loop arm): a loop's stop poll — bare at a
// [?loop]'s head (once a round) and at every item inside a loop over items
// (IDX the C index, unused). The every-64th-item stride ((idx & 63) == 0)
// cut n-body's 15 polls a step (~3.6 ns of 68 ns) but made spectral-norm's
// inner A(i, j) * u[j] loop 6.4-8.3 % slower on arm64: there the bare poll's
// load and untaken branch run faster than the stride, a down-counter, 64-item
// strips or no poll at all (the TRAIN 198 core pin's NATIVE-TIME BLOCK).
// native_fscan_on: a first-match comprehension over a short collection is
// scanned without a branch first (for_first_scan; CX_NATIVE_FSCAN=0: off,
// read when a unit is generated)
const native_fscan_on = os.getenv('CX_NATIVE_FSCAN') != '0'

// native_fscan_max: the longest collection for_first_scan's pass reads whole
const native_fscan_max = 16

// native_fscan_calls: the calls a scanned filter's code may make — each reads
// its argument and nothing else
const native_fscan_calls = ['cxn_f', 'cxn_u']

// native_fscan_pure reports whether C is a straight line of assignments to
// plain C variables that reads values and does nothing else — no way out of
// the unit (`return`, `goto`), no block or branch, nothing of the run
// (`ctx`: the arena, the host, the signal word) and no call but
// native_fscan_calls. Such code can run for an item the comprehension never
// reaches with nothing to show for it: an int division, a checked add, a
// string comparison, an allocation and a host call each carry one of the
// refused marks.
fn native_fscan_pure(c string) bool {
	for bad in ['return', 'goto', 'ctx', '{', '}', ':', '?', 'volatile', '++', '--', '/*',
		'"', "'"] {
		if c.contains(bad) {
			return false
		}
	}
	// a call: a name right before `(` (a cast's `(` follows `)` or `(`)
	for i := 1; i < c.len; i++ {
		if c[i] != `(` {
			continue
		}
		mut j := i
		for j > 0 && (c[j - 1].is_alnum() || c[j - 1] == `_`) {
			j--
		}
		if j < i && c[j..i] !in native_fscan_calls {
			return false
		}
	}
	// each statement writes a plain variable
	for st in c.split(';') {
		t := st.trim_space()
		if t == '' {
			continue
		}
		eq := t.index('=') or { return false }
		lhs := t[..eq].trim_space()
		if lhs == '' || eq + 1 >= t.len || t[eq + 1] == `=` {
			return false
		}
		for ch in lhs {
			if !(ch.is_alnum() || ch == `_`) {
				return false
			}
		}
	}
	return true
}

// for_first_scan: `[$first [?for [in … $rows] [where C] [take 1] [yield Y]]]`
// over a collection of at most native_fscan_max items picks its first match
// without a branch that depends on the items
// (https://github.com/cx-home/cx-private/issues/2052: fasta draws each of its
// 200,000,000 letters with it, the loop left at the first row whose
// cumulative probability exceeds a random draw — a branch the processor
// cannot predict, one miss a letter, and the next letter's seed waits behind
// each. box-2, the letter loop's C per 100,000,000 letters: 1.49 s -> 0.83 s
// over the 15-row table, 1.23 s -> 0.52 s over the 4-row one).
// The loop was written `for (i = 0; i < n; i++) { poll; <item and C's code>
// if (c) { … goto done; } }`. When the item's and C's code is a straight
// line of pure assignments (native_fscan_pure), a pass before the loop runs
// that code for every item from the last to the first and keeps the lowest
// index whose C holds (a conditional move, no branch on C), and the loop
// starts at that index — at n when no item matches, so it makes no round.
// The items before the start are the ones whose C is false: the loop made
// nothing of them but that test. The loop itself is unchanged, and a longer
// collection starts it at 0 as before.
fn (mut g NGen) for_first_scan(loop int, llen int, body int, ifpos int, src string, ii string, pv string) {
	if loop < 0 || llen <= 0 || body < loop + llen || ifpos < body || ifpos > g.b.len {
		return
	}
	rc := g.b.after(body)[..ifpos - body]
	if !native_fscan_pure(rc) || !native_fscan_pure('x_ = ${pv};') {
		return
	}
	tail := g.b.after(loop + llen)
	g.b.go_back_to(loop)
	st := g.t(nty(.i64_))
	g.b.writeln('  ${st} = 0;')
	g.b.writeln('  if (${src}->n <= ${native_fscan_max}) { ${st} = ${src}->n; for (${ii} = ${src}->n - 1; ${ii} >= 0; ${ii}--) { /* cxn fscan */')
	g.b.write_string(rc)
	g.b.writeln('  ${st} = (${pv}) ? ${ii} : ${st}; } }')
	g.b.writeln('  for (${ii} = ${st}; ${ii} < ${src}->n; ${ii}++) {')
	g.b.write_string(tail)
	if native_trace {
		native_tr('cx-native: first-match scan without a branch')
	}
}

// lcr_from: a [?loop]'s release block (NGen.lcr) was written at or after `pos` — for_sum_strip,
// which writes the text from its loop line on again longer, leaves such a round as it is.
fn (g &NGen) lcr_from(pos int) bool {
	for _, rs in g.lcr {
		for p in rs {
			if p >= pos {
				return true
			}
		}
	}
	return false
}

// for_sum_strip writes a summing round's loop line (at `loop`, `llen` long: 'for (ii = 0; ii < n;
// ii++) {') again as nsink_strip_head's two loops and closes the outer one with nsink_strip_tail:
// gen_for wrote the round's float adds bare (nsink_f64_add_bare), at most one a step. Called after
// the round's own braces, once its marks (for_drop_mark) are read.
fn (mut g NGen) for_sum_strip(loop int, llen int, ii string, n string, accf string, acct string, accn string) {
	if loop < 0 || llen <= 0 || loop + llen > g.b.len {
		g.why = 'for_ sum strip: no loop line'
		g.nok()
		return
	}
	tail := g.b.after(loop + llen)
	g.b.go_back_to(loop)
	lim := g.t(nty(.i64_))
	g.b.writeln(nsink_strip_head(ii, n, lim, accn))
	g.b.write_string(tail)
	g.b.writeln(nsink_strip_tail(ii, n, accf, acct, accn))
	if native_trace {
		native_tr('cx-native: sum strip-mined at its blocks')
	}
}

fn sig_poll(idx string) string {
	_ = idx
	return '  if (*ctx->sig) return 1;'
}
