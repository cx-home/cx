@[has_globals]
module code

import cx
import os
import math

// compiled_kernel.v — the compact tier (https://github.com/cx-home/cx-core-code/issues/308).
//
// A compiled def's tree (CN) costs a frame per node and a full run per def call:
// n-body's `pull` — two gets, seven lets, some twenty float operations, two
// records and two puts — ran 23,367 instructions a call on the tree, a call of
// `squared` 1,400, of `math:sqrt` 1,300, a put 2,800. A def whose body is
// STRAIGHT-LINE is lowered once to a flat list of fixed-size operations over
// registers in the run's C frame — f64 registers for floats, i64 for positions,
// Node registers for records and arrays — and run by one loop (run_kernel):
//
//   - its parameters; a free float const; float literals;
//   - a one-name field of a record held in a slot (the site's cached shape
//     position, CN.phit — the guard CRun.fexpr_kid makes);
//   - + - * over two to eight floats and a binary /, folded exactly as CRun.fexpr
//     folds them: the same order, the same fused multiply-adds in the same
//     places (fused_arith.v), so the bits are the tree's, the walker's and
//     native code's (UNIFORMITY, FMA-1);
//   - `[$sqrt X]` and `[$math:sqrt X]` (the module's def is the builtin itself);
//   - a call of cx-stdlib/array's get and put forwarders (what arr_native_get /
//     arr_native_put answer for a plain array under 32 items and an int position
//     inside it; a put written over a put copies the array once);
//   - a map literal of plain string keys (the shaped record exec_map_lit builds);
//   - a [?let] chain over those;
//   - a call of a def whose own body lowers so (inlined: `squared`).
//
// THE BAIL RULE IS THE TREE'S. Every guard — an argument or field of another
// kind, a record shape the site has not cached, a position out of range, a zero
// divisor, an array of 32 items or more — leaves the kernel before it answers,
// and the caller (run_compiled_y) runs the def on the tree, which answers or
// refuses as it always did. A kernel allocates and does nothing else, so the
// tree's run observes nothing of the attempt. Nothing is lowered that the tree
// would evaluate and the kernel would not: a binding or an inlined argument the
// body never reads refuses the lowering.
//
// A kernel is built for a def over one defining scope and holds what it found
// there: every name it resolved (the forwarders, the inlined defs, the free
// consts) with the scopes' write counts and sizes (Scope.gen, closures.len —
// BokMemo's rule) and the program state's module alias generation. A run
// checks them first; when one moved the kernel is rebuilt (a few times, then
// the def stays on the tree).
//
// A KERNEL AT A SITE. A [?reduce]'s step and a comprehension's [yield] inside a
// def that itself stays on the tree (n-body's `advance`) are lowered the same
// way, their inputs the run's slots (CRun.site_kernel): the step's call of
// `pull` is inlined into it, so a fold's step costs the kernel's loop and no
// call.
//
// A FOLD'S ACCUMULATOR WRITTEN IN PLACE. When a fold's step kernel answers a
// chain of puts over its accumulator, every put's value a record literal, the
// first step copies the accumulator's array once (the caller's array is never
// written) and notes what it made: the new array, and the positions holding
// records it built (KOwn). Nothing else holds them — the kernel reads the
// accumulator only as the base of its gets and of that put, reads the records it
// gets only by field (kernel_inplace_ok checks every use), and answers only the
// array — so the next step of the same fold, handed that array back, writes its
// puts in the array itself and a record it owns field by field; a position
// holding another record gets a new one, owned from then on. Every read of the
// step is made before its first write, and every write's guard before the first
// write. A step the kernel does not answer (a guard: the tree runs it) ends the
// ownership: the next kernel step copies again. n-body's ten pulls a step made
// ten arrays and twenty records; they make one array and five records.
//
// A COMPREHENSION OVER THE FOLD'S OWN ARRAY. `[?for-array [in $b [?reduce …]]
// [yield {…}]]` (n-body's `advance`): when the fold ended owning its array
// (KOwn) and the yield's kernel answers one record literal and reads the item
// only by field (kernel_yield_ok), each yield is written into the record the
// fold built at that position — every read of a yield is made before its
// write — and the comprehension answers the fold's array itself
// (CRun.for_fold_try). A yield the kernel does not answer ends it: the records
// written so far are the answer's first items, the rest are yielded as always.
// Nothing else ever held the array or those records, so a bail after it reruns
// the def over values nothing wrote.
//
// A LOOP'S DEAD ARRAY AS THE NEXT FOLD'S COPY. A [?loop] whose [continue] hands
// its slot to a def and takes the def's answer back (cn_loop_reuse, with no get
// of the slot in the body) holds, after such a comprehension, an array nothing
// else holds, its records all numbers (KFresh: the def's root comprehension
// tells the [continue] waiting for it). When the next turn's call answers such
// an array again, the slot's old one is dead: it becomes the thread's spare
// (g_kf_spares), and the next copying fold step writes its copy there — the
// array and its records field by field — instead of making new blocks. The
// caller's array is still never written (a bail reruns over it untouched).
// n-body's step made two arrays and ten records; it makes none.
//
// CX_KERNEL=0 keeps every def on the tree (the differ, as CX_COMPILED_DEFS=0 is
// for the tree itself). The kernel runs only where native code answers no call
// (CX_NATIVE=0 — the interpreted cell — or a test's g_native_try_off), never
// under --strict, and not in the wasm build.

const kernel_env_off = os.getenv('CX_KERNEL') == '0'

const kernel_trace = os.getenv('CX_KERNEL_TRACE') == '1'

// the register files and the operation list a kernel may have; a body past
// them stays on the tree
const kernel_max_f = 96
const kernel_max_i = 64
const kernel_max_n = 32
const kernel_max_ins = 256
const kernel_inline_depth = 4

// kernel_chain_max: the kernels one def keeps (one per defining scope it ran
// over, a rebuilt one included); past them the def's runs over a new scope stay
// on the tree
const kernel_chain_max = 4

// kernel_builds_max: the kernels built for one def before it stays on the tree
// (a scope written between its calls makes each kernel stale)
const kernel_builds_max = u8(32)

// kernel_min_runs: the tree runs a def answers before its kernel is built —
// they fill the field sites' shape positions (CN.phit) and the literals' shapes
// (CN.mshape) the kernel reads
const kernel_min_runs = u64(2)

__global (
	// g_kernel_off: a test's switch (CX_KERNEL=0 for one process)
	g_kernel_off bool
	// g_kernel_probe: count the kernel's runs, bails and builds (tests)
	g_kernel_probe  bool
	g_kernel_runs   u64
	g_kernel_bails  u64
	g_kernel_builds u64
	// g_kernel_inplace: the fold steps that wrote their accumulator in place
	g_kernel_inplace u64
	// g_kernel_forin: the comprehensions that answered their fold's own array;
	// g_kernel_spare: the fold steps that copied into a loop's dead array
	g_kernel_forin u64
	g_kernel_spare u64
	// g_kernel_scans: the first-match scans answered from a fold's judged table
	g_kernel_scans u64
	// g_kf_spares: one dead array per thread (ru_spare_slot's index), in a
	// process-wide table as g_ru_spares is: the collector scans globals
	g_kf_spares [2048]cx.Node
)

// KFresh: a [continue] waiting for a call of the def `cd` (exec_ru_fresh); the
// def's root comprehension, when it answers its fold's own array with every
// record's values numbers, leaves that array here
struct KFresh {
mut:
	cd  voidptr
	arr cx.Node
}

@[thread_local]
__global (
	g_kf_cell &KFresh
)

enum KK as u8 {
	any // the lowering's choice
	f   // a float (f64 register)
	i   // an int position (i64 register)
	arr // a plain array node
	rec // a shaped record
	val // any other value (never an element or a lazy record)
	seq // a comprehension's source, as the slot holds it (the scan judges it)
}

enum KOp as u8 {
	arg_f // f[a] = argument b, a float
	arg_i // i[a] = argument b, an int
	arg_n // n[a] = argument b; d: 0 any value, 1 array, 2 shaped record
	const_f // f[a] = fconst[b]
	const_i // i[a] = iconst[b]
	aget // n[a] = item i[c] of array n[b]; d as arg_n
	chk_shape // record n[b] has the shape shapes[c], or the run leaves
	fld_f // f[a] = the float value at position c of record n[b] (its shape checked)
	fld_i // i[a] = the int value …
	fld_n // n[a] = the value …; d as arg_n
	fadd // f[a] = f[b] + f[c]
	fsub
	fmul
	fdiv // a zero divisor bails
	fsqrt // f[a] = sqrt(f[b])
	fma // f[a] = fma(f[b], f[c], f[d])
	fnma // f[a] = fma(-f[b], f[c], f[d])
	fms // f[a] = fma(f[b], f[c], -f[d])
	mkrec // n[a] = the record of shape shapes[b], its d values recs[c ..]
	aput_open // the put buffer = the items of array n[b]; its d writes are ins[c ..]
	aput_set // the put buffer's position i[c] = n[d]
	mkrec_at // the put buffer's position i[e] = the record of shape shapes[b], its d values recs[c ..]
	aput_close // n[a] = a new array of the put buffer (the array n[b] itself, written in place)
	iadd // i[a] = i[b] + i[c]; past int64 the run leaves
	isub
	imul
	imod // i[a] = i[b] % i[c] (the dividend's sign; a divisor of -1 answers 0, of 0 leaves)
	i2f // f[a] = i[b] as a float ([cast X :float] of an int)
	i2n // n[a] = the int i[b] as a value
	scan_gt // n[a] = the second item of the first pair of the source n[b] whose first item, a float, exceeds f[c]; none leaves
	scat // n[a] = the text of n[b] then the text of n[c], both plain strings
	ret_f // answer f[a]
	ret_n // answer n[a]
	// a [?loop] as a kernel (lower_loop): mov_i / mov_n write a loop name's
	// register (e: the name's number + 1; d: the value is an array this run made
	// and nothing else holds), aget_i reads an array's int item, br_i goes to d
	// unless the int test c holds, jmp is a [continue]'s way back to the head,
	// ret_i a [break] of an int, revpre the join that answers an array with its
	// first c items reversed (e: the loop name it is written back to, + 1)
	mov_i
	mov_n
	aget_i
	br_i
	jmp
	ret_i
	revpre
	// a def's [?if] with an arm the kernel lowers (lower_ifroot): decl leaves the
	// run for the arm it does not (no guard: the tree runs the def); a loop
	// inlined in such an arm ends at lend — the loop's own array, dead now, is
	// the thread's spare (b, c as ret_i), i[d] = i[e], on to a; alen reads an
	// array's length, imax / imin the larger / smaller of two ints; join answers
	// the b slices that follow it (jpc: array n[b] from i[c], i[d] items — as
	// arr_native_subarray spans them) as one array
	decl
	lend
	alen
	imax
	imin
	join
	jpc
}

struct KIns {
mut:
	op KOp
	a  int
	b  int
	c  int
	d  int
	e  int
}

// KOwn: what a fold's kernel steps made and nothing else holds — the array the
// last step answered (arr, its ArrayNode) and the positions (bit p-1) holding a
// record a step built; k the kernel they belong to
// into / wrote: a comprehension's yield (for_fold_try) — the record the kernel's
// answer (its last mkrec, CKernel.y_pc) is written into when it has that shape,
// and whether it was
struct KOwn {
mut:
	k     voidptr
	arr   voidptr
	mask  u32
	into  voidptr
	wrote bool
	// app: a fold over a range whose step answers its accumulator's record with
	// one text field grown (fasta's line; kernel_append_ok) — rec the record
	// the last step made or wrote (its ShapedMap), buf / cap the text's block,
	// made by a step of this fold and held by that record alone
	app bool
	rec voidptr
	buf voidptr
	cap int
	// sc: the fold's judged first-match table (KScan), or nil
	sc voidptr
}

// kernel_scan_max: the rows a KScan holds (fasta's larger table has 15)
const kernel_scan_max = 16

// kernel_loop_turns: the turns a loop's kernel runs before it leaves the run
// (the tree's loop asks for a signal, a timeout and a cancelled worker at
// every turn; a kernel asks for the signal alone)
const kernel_loop_turns = 1 << 16

// KScan: the table a fold's first-match scan (scan_gt) reads, judged once for
// the fold instead of at every step — src the source value (held here, so its
// address names it while the fold runs), n the rows from the first that are
// (float, value) pairs with a plain string for the value, p their floats and
// l the address of each row's value. A scan that finds no row among them
// leaves the run (the row after them, if any, is one the scan refuses).
struct KScan {
mut:
	src cx.Node
	key voidptr
	n   int
	p   [kernel_scan_max]f64
	l   [kernel_scan_max]voidptr
}

// kernel_scan_fill judges the rows of `src` (scan_gt's own tests, row by row)
// into sc; false: not a plain sequence (the scan leaves the run as before)
fn kernel_scan_fill(scp &KScan, src cx.Node) bool {
	mut sc := unsafe { &KScan(scp) }
	items := for_plain_items(src) or { return false }
	mut n := 0
	for pr in items {
		if n >= kernel_scan_max || !pr.is_element() {
			break
		}
		pe := pr.element()
		if (pe.name != seq_marker_name && pe.name != '') || pe.items.len != 2 || pe.attrs.len > 0
			|| pe.items[1].is_element() {
			break
		}
		p := pe.items[0]
		lt := pe.items[1]
		if p.nkind != .scalar_node || p.skind != .float_type || lt.nkind != .scalar_node
			|| lt.skind != .string_type || lt.flags != 0 {
			break
		}
		sc.p[n] = crun_float_payload(p)
		sc.l[n] = unsafe { voidptr(&pe.items[1]) }
		n++
	}
	sc.src = src
	sc.key = kernel_ptr(&src)
	sc.n = n
	return true
}

// KSlot: the kernels of one def or one site (CompiledDef.ks, CN.ks), newest
// first; no: the body is outside the tier (asked once) or was rebuilt too
// often; seen: a site's evaluations before its kernel is built
struct KSlot {
mut:
	kern   &CKernel = unsafe { nil }
	no     bool
	builds u8
	seen   u8
}

// KPut: a put chain the lowering wrote — its open's index, the base array's
// register, the answer's register, and whether every value is a record literal
struct KPut {
	open int
	base int
	res  int
	recs bool
}

// KRec: one value of a record a kernel builds — a float register or a Node register
struct KRec {
	isf bool
	reg int
}

// KScope: a scope a kernel resolved a name in, as it stood then
struct KScope {
	ds   &Scope = unsafe { nil }
	gen  u64
	clen int
}

@[heap]
struct CKernel {
mut:
	ins    []KIns
	fconst []f64
	iconst []i64
	// shapes: the record shapes the kernel was built for — the shape each
	// field site had cached (CN.phit) and each literal's own (CN.mshape); a
	// record of another shape leaves the run (chk_shape)
	shapes []&cx.MapShape
	recs  []KRec
	nf    int
	ni    int
	nn    int
	// puts: the kernel has a put (it needs the put buffer)
	puts bool
	// ds: the defining scope the kernel was built over; scopes: every scope a
	// name was resolved in; state / agen: the program state and its module
	// alias generation
	ds     &Scope = unsafe { nil }
	scopes []KScope
	state  voidptr
	agen   u64
	// cds: the defs inlined, counted as their runs (cd_count)
	cds []&CompiledDef
	// oks / bails: the runs that answered and that left by a guard
	oks   u64
	bails u64
	// ip_arg: the argument (a slot, for a site's kernel) whose array the
	// kernel's answer is a put chain over, every value a record literal, with
	// nothing else keeping the array or a record read from it
	// (kernel_inplace_ok); -1 none. ip_open: that chain's aput_open
	ip_arg  int = -1
	ip_open int = -1
	// y_pc: the kernel's answer is the record its operation y_pc makes (a mkrec
	// just before the ret), -1 otherwise; y_slot: the slot kernel_yield_ok
	// answered yes for (-2 not asked, -1 no)
	y_pc   int = -1
	y_slot int = -2
	// ap_scat: the kernel answers a record of its argument record's shape, one
	// value the argument's own text field with a text appended (the scat at
	// ap_scat, just before the record), nothing else keeping the argument, its
	// text or the new text (kernel_append_ok); ap_rec: the argument's register
	ap_scat int = -1
	ap_rec  int = -1
	// hosted: built for a walker-hosted run's site (CRun.hosted): its free
	// names are slots the run fills from the evaluating frame, once a run
	// (frees; kernel_hosted_fill), and the builtins it took for unshadowed
	// (bnames) are asked of that frame at each run too
	hosted bool
	frees  []KFree
	bnames []string
	// next: the def's other kernels (KSlot.kern is the newest)
	next &CKernel = unsafe { nil }
}

// KBind: what a slot of a frame being lowered holds
struct KBind {
mut:
	// st: 0 unbound, 1 a parameter of the kernel's own def, 2 an expression
	// not yet lowered, 3 lowered (kind, reg), 4 being lowered
	st   u8
	n    &CN = unsafe { nil }
	f    int
	arg  int
	kind KK
	reg  int
	// must: a [?let] binding or an inlined call's argument — the tree
	// evaluates it whether or not the body reads it, so the body must
	must bool
}

struct KFrame {
	cd   &CompiledDef = unsafe { nil }
	ds   &Scope       = unsafe { nil }
	base int
}

struct KFree {
	name string
	slot int
}

struct KB {
mut:
	// hosted: the kernel of a walker-hosted run's site (CKernel.hosted)
	hosted bool
	k      &CKernel   = unsafe { nil }
	env    &MatchEnv  = unsafe { nil }
	frames []KFrame
	binds  []KBind
	why    string
	depth  int
	// slots: the kernel's inputs are its def's slots (a site's kernel)
	slots bool
	puts  []KPut
	// chk: the shape each record register was checked for (chk_shape written)
	chk map[int]int
	// looped: the root is a [?loop] (lower_loop) — lslots its names' slots,
	// lregs / lkinds their registers, lhead the first operation of a turn;
	// rev_var: the loop name (+ 1) whose own array a [continue] value being
	// lowered may reverse in place; jsl_ok: resolve takes a join of slices
	looped  bool
	lslots  []int
	lregs   []int
	lkinds  []KK
	lhead   int
	rev_var int
	jsl_ok  bool
	// ifroot: the root is an [?if] with an arm lowered (lower_ifroot); a loop in
	// it is inlined (lexit): its [break] writes lres and goes to the loop's end
	// (lends: the lend operations to patch). lb: the number of the loop's first
	// name (lnum: the names numbered so far); pfloor: the first binding the
	// loop's own frames hold (force_pending and an arm's check read from it)
	ifroot bool
	lexit  bool
	lres   int
	lends  []int
	lb     int
	lnum   int
	pfloor int
	// awhy: why an arm of the root [?if] was not lowered (the trace says it)
	awhy string
}

fn (mut kb KB) fail(why string) (int, KK) {
	if kb.why == '' {
		kb.why = why
	}
	return -1, KK.any
}

fn (mut kb KB) emit(op KOp, a int, b int, c int, d int) {
	kb.k.ins << KIns{
		op: op
		a:  a
		b:  b
		c:  c
		d:  d
	}
}

fn (mut kb KB) emit5(op KOp, a int, b int, c int, d int, e int) {
	kb.k.ins << KIns{
		op: op
		a:  a
		b:  b
		c:  c
		d:  d
		e:  e
	}
}

// reg answers a new register of the kind's file, -1 past the file
fn (mut kb KB) reg(kind KK) int {
	if kb.k.ins.len >= kernel_max_ins {
		kb.fail('the body is longer than a kernel')
		return -1
	}
	match kind {
		.f {
			if kb.k.nf >= kernel_max_f {
				kb.fail('float registers')
				return -1
			}
			kb.k.nf++
			return kb.k.nf - 1
		}
		.i {
			if kb.k.ni >= kernel_max_i {
				kb.fail('int registers')
				return -1
			}
			kb.k.ni++
			return kb.k.ni - 1
		}
		else {
			if kb.k.nn >= kernel_max_n {
				kb.fail('value registers')
				return -1
			}
			kb.k.nn++
			return kb.k.nn - 1
		}
	}
}

// shape answers the index of `sh` in the kernel's shapes
fn (mut kb KB) shape(sh &cx.MapShape) int {
	for i, x in kb.k.shapes {
		if voidptr(x) == voidptr(sh) {
			return i
		}
	}
	kb.k.shapes << unsafe { sh }
	return kb.k.shapes.len - 1
}

fn (mut kb KB) note_scope(ds &Scope) {
	if isnil(ds) {
		return
	}
	for s in kb.k.scopes {
		if voidptr(s.ds) == voidptr(ds) {
			return
		}
	}
	kb.k.scopes << KScope{
		ds:   unsafe { ds }
		gen:  ds.gen
		clen: ds.closures.len
	}
}

fn (mut kb KB) new_frame(cd &CompiledDef, ds &Scope) int {
	kb.frames << KFrame{
		cd:   unsafe { cd }
		ds:   unsafe { ds }
		base: kb.binds.len
	}
	for _ in 0 .. cd.nslots {
		kb.binds << KBind{}
	}
	return kb.frames.len - 1
}

// kind_d: an operation's d operand for a Node register of the kind asked
fn kind_d(k KK) int {
	return match k {
		.arr { 1 }
		.rec { 2 }
		.seq { 3 }
		else { 0 }
	}
}

// demand answers the register holding slot `slot` of frame `f` as the kind
// `want`, lowering what it is bound to on its first read
fn (mut kb KB) demand(f int, slot int, want KK) (int, KK) {
	if slot < 0 || slot >= kb.frames[f].cd.nslots {
		return kb.fail('a slot outside the frame')
	}
	ix := kb.frames[f].base + slot
	st := kb.binds[ix].st
	if st == 3 {
		have := kb.binds[ix].kind
		if want == .any || want == have || (want == .val && (have == .arr || have == .rec)) {
			return kb.binds[ix].reg, have
		}
		return kb.fail('a name read as two kinds')
	}
	if st == 1 {
		kind := if want == .any { KK.val } else { want }
		r := kb.reg(kind)
		if r < 0 {
			return -1, KK.any
		}
		match kind {
			.f { kb.emit(.arg_f, r, kb.binds[ix].arg, 0, 0) }
			.i { kb.emit(.arg_i, r, kb.binds[ix].arg, 0, 0) }
			else { kb.emit(.arg_n, r, kb.binds[ix].arg, 0, kind_d(kind)) }
		}
		kb.binds[ix].st = 3
		kb.binds[ix].kind = kind
		kb.binds[ix].reg = r
		return r, kind
	}
	if st == 2 {
		kb.binds[ix].st = 4
		r, kind := kb.lower(kb.binds[ix].n, kb.binds[ix].f, want)
		if r < 0 {
			return -1, KK.any
		}
		kb.binds[ix].st = 3
		kb.binds[ix].kind = kind
		kb.binds[ix].reg = r
		return r, kind
	}
	return kb.fail('a slot the kernel does not bind')
}

// lower writes the operations that answer node `n` of frame `f` as the kind
// `want` (.any: the node's own kind) and answers the register and its kind;
// -1 refuses the whole lowering (kb.why)
fn (mut kb KB) lower(n &CN, f int, want KK) (int, KK) {
	if kb.k.ins.len >= kernel_max_ins {
		return kb.fail('the body is longer than a kernel')
	}
	match n.k {
		.lit {
			if n.v.nkind == .scalar_node && n.v.skind == .float_type && (want == .f || want == .any) {
				r := kb.reg(.f)
				if r < 0 {
					return -1, KK.any
				}
				kb.k.fconst << crun_float_payload(n.v)
				kb.emit(.const_f, r, kb.k.fconst.len - 1, 0, 0)
				return r, KK.f
			}
			if n.v.is_int() && n.v.skind == .int_type && (want == .i || want == .any) {
				r := kb.reg(.i)
				if r < 0 {
					return -1, KK.any
				}
				kb.k.iconst << n.v.int_value()
				kb.emit(.const_i, r, kb.k.iconst.len - 1, 0, 0)
				return r, KK.i
			}
			return kb.fail('a literal of another kind')
		}
		.local {
			return kb.demand(f, n.slot, want)
		}
		.free {
			if kb.hosted {
				s := kb.free_slot(n, f)
				if s < 0 {
					return kb.fail('a free name of a hosted run with no slot (${n.name})')
				}
				return kb.demand(f, s, want)
			}
			return kb.lower_free(n, f, want)
		}
		.path {
			return kb.lower_path(n, f, want)
		}
		.op {
			return kb.lower_op(n, f, want)
		}
		.let_ {
			return kb.lower_let(n, f, want)
		}
		.map_ {
			return kb.lower_map(n, f, want)
		}
		.call_d {
			return kb.lower_call(n, f, want)
		}
		.call_b {
			return kb.lower_builtin(n, f, want)
		}
		.cast {
			return kb.lower_cast(n, f, want)
		}
		.loop_ {
			return kb.lower_loop(n, f, want)
		}
		.if_ {
			return kb.lower_ifroot(n, f)
		}
		else {
			return kb.fail('a node the kernel does not lower (${n.k})')
		}
	}
}

// free_slot: a hosted run's free name as the slot the run reads it into, once
// a run (exec_node's .free arm: fmask / fset) — the kernel reads that slot as
// any other input and kernel_hosted_fill fills it before the kernel's first
// step of the run; -1 when the name has no slot
fn (mut kb KB) free_slot(n &CN, f int) int {
	if !kb.hosted || f != 0 || n.k != .free || n.slot < 0 || n.slot >= kb.frames[0].cd.nslots {
		return -1
	}
	for fr in kb.k.frees {
		if fr.slot == n.slot {
			return n.slot
		}
	}
	kb.k.frees << KFree{
		name: n.name
		slot: n.slot
	}
	return n.slot
}

// lower_free: a free name that is a float const of the defining scope
// (CRun.free_read's last step — a kernel's def has no capture and is not
// hosted), read once here: the scope's write count is in the kernel's memo
fn (mut kb KB) lower_free(n &CN, f int, want KK) (int, KK) {
	if want != .f && want != .i && want != .any {
		return kb.fail('a free name that is not read as a number')
	}
	ds := kb.frames[f].ds
	if isnil(ds) {
		return kb.fail('no scope')
	}
	pv := unsafe { &cx.Node(ds.bindings.value_ptr(n.name)) }
	if isnil(pv) {
		return kb.fail('a free name the scope does not bind (${n.name})')
	}
	v := unsafe { *pv }
	if v.nkind == .scalar_node && v.skind == .int_type && want != .f {
		// an int const (fasta's im)
		kb.note_scope(ds)
		ri := kb.reg(.i)
		if ri < 0 {
			return -1, KK.any
		}
		kb.k.iconst << unsafe { *(&i64(voidptr(&v.u))) }
		kb.emit(.const_i, ri, kb.k.iconst.len - 1, 0, 0)
		return ri, KK.i
	}
	if v.nkind != .scalar_node || v.skind != .float_type || want == .i {
		return kb.fail('a free name that is not a float (${n.name})')
	}
	kb.note_scope(ds)
	r := kb.reg(.f)
	if r < 0 {
		return -1, KK.any
	}
	kb.k.fconst << crun_float_payload(v)
	kb.emit(.const_f, r, kb.k.fconst.len - 1, 0, 0)
	return r, KK.f
}

// lower_path: `$v.name`, v a slot (exec_path's shaped read through CN.phit)
fn (mut kb KB) lower_path(n &CN, f int, want KK) (int, KK) {
	if (n.c.kinds.len == 1 && n.c.kinds[0] == 'gcol') || n.kids.len != 1 || n.kids[0].k != .local
		|| n.steps.len != 1 || n.steps[0].name_kind != '' {
		return kb.fail('a path that is not a one-name field of a slot')
	}
	// the shape the site's tree runs cached and the name's position in it
	// (exec_path's hit): the kernel is built for that shape — the record's
	// shape is checked once per register, then every field is a position
	h := unsafe { &CPathHit(C.atomic_load_ptr(voidptr(&n.phit))) }
	if isnil(h) || isnil(h.shape) || h.idx < 0 || h.idx >= h.shape.keys.len {
		return kb.fail('a field site that has cached no shape (${n.steps[0].name})')
	}
	base, _ := kb.demand(f, n.kids[0].slot, .rec)
	if base < 0 {
		return -1, KK.any
	}
	si := kb.shape(h.shape)
	if base in kb.chk {
		if kb.chk[base] != si {
			return kb.fail('a record read as two shapes')
		}
	} else {
		kb.chk[base] = si
		kb.emit(.chk_shape, 0, base, si, 0)
	}
	if want == .f {
		r := kb.reg(.f)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.fld_f, r, base, h.idx, 0)
		return r, KK.f
	}
	if want == .i {
		r := kb.reg(.i)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.fld_i, r, base, h.idx, 0)
		return r, KK.i
	}
	kind := if want == .any { KK.val } else { want }
	r := kb.reg(kind)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.fld_n, r, base, h.idx, kind_d(kind))
	return r, kind
}

// lower_product: a product operand's fused factors — the prefix folded from
// its first factor, the last factor as it is (CRun.fexpr_product)
fn (mut kb KB) lower_product(k &CN, f int) (int, int) {
	if k.kids.len > 8 {
		kb.fail('a product of more than eight')
		return -1, -1
	}
	mut a := -1
	for i := 0; i < k.kids.len - 1; i++ {
		x, _ := kb.lower(k.kids[i], f, .f)
		if x < 0 {
			return -1, -1
		}
		if i == 0 {
			a = x
		} else {
			r := kb.reg(.f)
			if r < 0 {
				return -1, -1
			}
			kb.emit(.fmul, r, a, x, 0)
			a = r
		}
	}
	b, _ := kb.lower(k.kids[k.kids.len - 1], f, .f)
	if b < 0 {
		return -1, -1
	}
	return a, b
}

// lower_op: + - * over two to eight floats, a binary / — CRun.fexpr's fold,
// step for step: a product written as an operand of + / - is fused into that
// step (fused_arith.v), everything else folds from the first operand in order
fn (mut kb KB) lower_op(n &CN, f int, want KK) (int, KK) {
	mut wi := want == .i
	if want == .any && kb.ifroot && n.kids.len == 2 && n.op in [.add, .sub, .mul]
		&& n.kids[0].k == .local {
		// an [?if] arm's value: two ints when the first name is one (a loop's count)
		_, k0 := kb.demand(f, n.kids[0].slot, .any)
		wi = k0 == .i
	}
	if wi {
		// two ints: + - * as the tree's int pair answers them (checked: past
		// int64 the run leaves and the tree answers); read as an int only
		// where the reader is an int operation (a [%], a cast, another of these)
		if n.kids.len != 2 || !(n.op in [.add, .sub, .mul]) {
			return kb.fail('an int operation the kernel does not lower (${n.name})')
		}
		a, _ := kb.lower(n.kids[0], f, .i)
		if a < 0 {
			return -1, KK.any
		}
		b, _ := kb.lower(n.kids[1], f, .i)
		if b < 0 {
			return -1, KK.any
		}
		r := kb.reg(.i)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(match n.op {
			.add { KOp.iadd }
			.sub { KOp.isub }
			else { KOp.imul }
		}, r, a, b, 0)
		return r, KK.i
	}
	if want != .f && want != .any {
		return kb.fail('an operation that is not read as a float')
	}
	if n.kids.len < 2 || n.kids.len > 8
		|| !(n.op in [.add, .sub, .mul] || (n.op == .div && n.kids.len == 2)) {
		return kb.fail('an operation the kernel does not lower (${n.name})')
	}
	fusing := n.op == .add || n.op == .sub
	mut acc := -1
	mut on := false
	mut pa := -1
	mut pb := -1
	for i, k in n.kids {
		if fusing && cn_product(k) {
			a, b := kb.lower_product(k, f)
			if a < 0 || b < 0 {
				return -1, KK.any
			}
			r := kb.reg(.f)
			if r < 0 {
				return -1, KK.any
			}
			if i == 0 {
				kb.emit(.fmul, r, a, b, 0)
				acc = r
				pa = a
				pb = b
				on = true
				continue
			}
			kb.emit(if n.op == .sub { KOp.fnma } else { KOp.fma }, r, a, b, acc)
			acc = r
			on = false
			continue
		}
		x, _ := kb.lower(k, f, .f)
		if x < 0 {
			return -1, KK.any
		}
		if i == 0 {
			acc = x
			continue
		}
		r := kb.reg(.f)
		if r < 0 {
			return -1, KK.any
		}
		if on {
			kb.emit(if n.op == .sub { KOp.fms } else { KOp.fma }, r, pa, pb, x)
			acc = r
			on = false
			continue
		}
		kb.emit(match n.op {
			.add { KOp.fadd }
			.sub { KOp.fsub }
			.mul { KOp.fmul }
			else { KOp.fdiv }
		}, r, acc, x, 0)
		acc = r
	}
	return acc, KK.f
}

// lower_let: the bindings are lowered where the body first reads them; one the
// body never reads refuses the lowering (build_kernel's last check)
fn (mut kb KB) lower_let(n &CN, f int, want KK) (int, KK) {
	if n.own || n.kids.len == 0 || n.slots.len != n.kids.len - 1 {
		return kb.fail('a let the kernel does not lower')
	}
	for i in 0 .. n.slots.len {
		if n.slots[i] < 0 || n.slots[i] >= kb.frames[f].cd.nslots {
			return kb.fail('a slot outside the frame')
		}
		ix := kb.frames[f].base + n.slots[i]
		if kb.binds[ix].st != 0 && !(kb.slots && f == 0 && kb.binds[ix].st == 1) {
			return kb.fail('a name bound twice')
		}
		kb.binds[ix] = KBind{
			st:   2
			n:    n.kids[i]
			f:    f
			must: true
		}
	}
	return kb.lower(n.kids[n.kids.len - 1], f, want)
}

// lower_map: a map literal of plain string keys — the shaped record
// exec_map_lit builds (one block), a float value written from its register
fn (mut kb KB) lower_map(n &CN, f int, want KK) (int, KK) {
	if want != .any && want != .val && want != .rec {
		return kb.fail('a record read as another kind')
	}
	if n.kids.len < 2 || n.c.keys.len != n.kids.len || n.c.kinds.len != n.kids.len
		|| n.c.asts.len != n.kids.len || n.mshape_no {
		return kb.fail('a map literal that makes no shaped record')
	}
	for k in n.c.kinds {
		if k != '' && k != 'string' {
			return kb.fail('a map literal with a typed key')
		}
	}
	for a in n.c.asts {
		// a bare word alone is read as its string (bare_collection_item_string);
		// an explicit call or a call with arguments answers its value
		if a is cx.ProgramCall && !a.explicit_call() && a.args().len == 0 {
			return kb.fail('a map literal with a bare word value')
		}
	}
	si := kb.map_shape(n)
	if si < 0 {
		return -1, KK.any
	}
	off := kb.lower_map_values(n, f)
	if off < 0 {
		return -1, KK.any
	}
	r := kb.reg(.rec)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.mkrec, r, si, off, n.kids.len)
	return r, KK.rec
}

// map_shape answers the index of a map literal's shared shape (CN.mshape, set
// by the literal's first tree evaluation; crun_literal_shape), -1 when it has none
fn (mut kb KB) map_shape(n &CN) int {
	sh := unsafe { &cx.MapShape(C.atomic_load_ptr(voidptr(&n.mshape))) }
	if isnil(sh) || sh.keys.len != n.kids.len {
		kb.fail('a map literal whose shape is not built yet')
		return -1
	}
	return kb.shape(sh)
}

// lower_map_values lowers a map literal's values and answers where their
// registers start in the kernel's recs; -1 refuses
fn (mut kb KB) lower_map_values(n &CN, f int) int {
	mut items := []KRec{cap: n.kids.len}
	for kid in n.kids {
		r, kd := kb.lower(kid, f, .any)
		if r < 0 {
			return -1
		}
		if kd == .i {
			// an int value: made a value first (i2n), so a record's values stay
			// float registers and value registers
			rn := kb.reg(.val)
			if rn < 0 {
				return -1
			}
			kb.emit(.i2n, rn, r, 0, 0)
			items << KRec{
				reg: rn
			}
			continue
		}
		if kd == .seq {
			kb.fail('a source kept in a record')
			return -1
		}
		items << KRec{
			isf: kd == .f
			reg: r
		}
	}
	off := kb.k.recs.len
	kb.k.recs << items
	return off
}

// map_lowers: lower_map's conditions that read no value
fn map_lowers(n &CN) bool {
	if n.kids.len < 2 || n.c.keys.len != n.kids.len || n.c.kinds.len != n.kids.len
		|| n.c.asts.len != n.kids.len || n.mshape_no {
		return false
	}
	for k in n.c.kinds {
		if k != '' && k != 'string' {
			return false
		}
	}
	for a in n.c.asts {
		if a is cx.ProgramCall {
			return false
		}
	}
	return true
}

// resolve answers the def a call_d site names in frame f's scope, with every
// check a compiled call makes that reads no argument (call_d_closure), and
// notes the scopes the answer depends on; nil refuses
fn (mut kb KB) resolve(n &CN, f int) &Closure {
	if n.jfat || (n.jsl && !kb.jsl_ok) || n.fstr != 0 || n.cxf || n.c.keys.len > 0 {
		kb.fail('a call form the kernel does not lower (${n.name})')
		return unsafe { nil }
	}
	// (n.sbf — no def under the name when the caller compiled — is a def's call
	// once the scope holds one: exec_call_d asks the scope first, as this does)
	ds := kb.frames[f].ds
	if isnil(ds) || n.name in ds.bindings {
		kb.fail('a call of a name the scope binds (${n.name})')
		return unsafe { nil }
	}
	if n.slot == 1 && !compiled_member_ok(n.name, *kb.env) {
		kb.fail('a module member the compiled tree leaves to the walker (${n.name})')
		return unsafe { nil }
	}
	kb.note_scope(ds)
	if n.name !in ds.closures {
		// a module member: the alias's module scope holds it (call_d_resolve)
		idx := n.name.index(':') or {
			kb.fail('no def (${n.name})')
			return unsafe { nil }
		}
		a := scope_alias_of(ds, n.name[..idx]) or {
			kb.fail('no module alias (${n.name})')
			return unsafe { nil }
		}
		if isnil(a.scope) {
			kb.fail('no module scope (${n.name})')
			return unsafe { nil }
		}
		kb.note_scope(a.scope)
	}
	clp := scope_closure_ptr(ds, n.name)
	if isnil(clp) {
		kb.fail('no def (${n.name})')
		return unsafe { nil }
	}
	if clp.declared_impure || clp.has_effects || clp.partial_target().len != 0
		|| clp.operator_head() != '' || clp.captured_len() != 0 {
		kb.fail('a def the kernel does not call (${n.name})')
		return unsafe { nil }
	}
	kb.note_scope(clp.defining_scope)
	return clp
}

// fwd_ok: the call's def is cx-stdlib's forwarder to the native `target` and
// the native would answer it (jsl_fwd's conditions)
fn (mut kb KB) fwd_ok(clp &Closure, target string, nparams int) bool {
	if g_fwd_native_off || clp.fwd_native() != target {
		return false
	}
	mut env := unsafe { kb.env }
	if !fwd_target_answers(clp, target, nparams, crun_no_labels, mut env) {
		return false
	}
	kb.note_scope(env.call_scope_of(clp.defining_scope))
	return true
}

// lower_call: a get, a put (a chain of puts written one over the other copies
// the array once), or a def whose own body lowers — inlined
fn (mut kb KB) lower_call(n &CN, f int, want KK) (int, KK) {
	if kb.hosted {
		// a call head may be a name of the evaluating frame
		return kb.fail('a def call in a hosted run')
	}
	if n.jsl {
		return kb.lower_jsl(n, f, want)
	}
	clp := kb.resolve(n, f)
	if isnil(clp) {
		return -1, KK.any
	}
	if clp.builtin_name != '' {
		// a module def that is its builtin (`math:sqrt`: ensure_module_scope
		// registers a self-forwarding def as the builtin's own closure) — the
		// call is the builtin's call (compiled_call_closure, invoke_closure_l)
		if clp.builtin_name != 'sqrt' || n.kids.len != 1 || (want != .f && want != .any) {
			return kb.fail('a builtin def the kernel does not lower (${n.name})')
		}
		x, _ := kb.lower(n.kids[0], f, .f)
		if x < 0 {
			return -1, KK.any
		}
		r := kb.reg(.f)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.fsqrt, r, x, 0, 0)
		return r, KK.f
	}
	fwd := clp.fwd_native()
	if fwd == 'arr-get' {
		if n.kids.len != 2 || !kb.fwd_ok(clp, 'arr-get', 2) {
			return kb.fail('a get the native would not answer')
		}
		if want == .f {
			return kb.fail('an array item read as a float')
		}
		if want == .i {
			// an int item (a loop's kernel: fannkuch-redux's first)
			ab, _ := kb.lower(n.kids[0], f, .arr)
			if ab < 0 {
				return -1, KK.any
			}
			ai, _ := kb.lower(n.kids[1], f, .i)
			if ai < 0 {
				return -1, KK.any
			}
			ar := kb.reg(.i)
			if ar < 0 {
				return -1, KK.any
			}
			kb.emit(.aget_i, ar, ab, ai, 0)
			return ar, KK.i
		}
		base, _ := kb.lower(n.kids[0], f, .arr)
		if base < 0 {
			return -1, KK.any
		}
		ix, _ := kb.lower(n.kids[1], f, .i)
		if ix < 0 {
			return -1, KK.any
		}
		kind := if want == .any { KK.val } else { want }
		r := kb.reg(kind)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.aget, r, base, ix, kind_d(kind))
		return r, kind
	}
	if fwd == 'arr-put' {
		return kb.lower_put(n, clp, f, want)
	}
	if fwd != '' {
		return kb.fail('a forwarder the kernel does not lower (${n.name})')
	}
	ccd := clp.compiled()
	if isnil(ccd) || isnil(ccd.root) || ccd.bind || ccd.impure || ccd.effectful
		|| ccd.nparam != n.kids.len || isnil(clp.defining_scope) {
		return kb.fail('a def with no positional compiled body (${n.name})')
	}
	if kb.depth >= kernel_inline_depth {
		return kb.fail('calls nested past the kernel')
	}
	nf := kb.new_frame(ccd, clp.defining_scope)
	base := kb.frames[nf].base
	for i, kid in n.kids {
		kb.binds[base + i] = KBind{
			st:   2
			n:    kid
			f:    f
			must: true
		}
	}
	kb.depth++
	r, kind := kb.lower(ccd.root, nf, want)
	kb.depth--
	if r < 0 {
		return -1, KK.any
	}
	kb.k.cds << unsafe { ccd }
	return r, kind
}

// kn_lit_int: the node is the int literal `v`
fn kn_lit_int(n &CN, v i64) bool {
	return n.k == .lit && n.v.is_int() && n.v.skind == .int_type && n.v.int_value() == v
}

// lower_jsl: the join of slices that answers an array with its first LEN items
// reversed — `[$array:join ([$array:reverse [$array:subarray A 1 LEN]],
// [$array:subarray A [+ LEN 1] [$count A]])]`, A and LEN names (fannkuch-redux's
// reversed-prefix) — as ONE operation (revpre); every name the forwarder the
// native answers (jsl_fwd's conditions). Lowered as a [continue]'s value for the
// loop name A is (rev_var), the reversal is written in the loop's own array
// once a turn of this run made it.
fn (mut kb KB) lower_jsl(n &CN, f int, want KK) (int, KK) {
	if want != .any && want != .arr && want != .val {
		return kb.fail('a join read as a number')
	}
	sq := n.kids[0]
	mut plain := true
	for p in sq.kids {
		if p.kids.len != 3 {
			plain = false
		}
	}
	if plain {
		return kb.lower_join(n, f)
	}
	if sq.kids.len != 2 || sq.kids[0].kids.len != 1 || sq.kids[1].kids.len != 3 {
		return kb.fail('a join of slices the kernel does not lower')
	}
	rv := sq.kids[0]
	hd := rv.kids[0]
	tl := sq.kids[1]
	kb.jsl_ok = true
	cj := kb.resolve(n, f)
	cr := kb.resolve(rv, f)
	ch := kb.resolve(hd, f)
	ct := kb.resolve(tl, f)
	kb.jsl_ok = false
	if isnil(cj) || isnil(cr) || isnil(ch) || isnil(ct) {
		return -1, KK.any
	}
	if !kb.fwd_ok(cj, 'arr-join', 1) || !kb.fwd_ok(cr, 'arr-reverse', 1)
		|| !kb.fwd_ok(ch, 'arr-subarray', 3) || !kb.fwd_ok(ct, 'arr-subarray', 3) {
		return kb.fail('a join of slices the natives would not answer')
	}
	a := hd.kids[0]
	ln := hd.kids[2]
	st := tl.kids[1]
	cnt := tl.kids[2]
	if a.k != .local || ln.k != .local || !kn_lit_int(hd.kids[1], 1) || tl.kids[0].k != .local
		|| tl.kids[0].slot != a.slot || st.k != .op || st.op != .add || st.kids.len != 2
		|| st.kids[0].k != .local || st.kids[0].slot != ln.slot || !kn_lit_int(st.kids[1], 1)
		|| cnt.k != .call_b || cnt.op != .b_count || cnt.kids.len != 1 || cnt.kids[0].k != .local
		|| cnt.kids[0].slot != a.slot {
		return kb.fail('a join of slices that is no reversed prefix')
	}
	ds := kb.frames[f].ds
	if isnil(ds) || cnt.name in ds.closures || cnt.name in ds.bindings {
		return kb.fail('a builtin name the scope binds (${cnt.name})')
	}
	ar, _ := kb.demand(f, a.slot, .arr)
	if ar < 0 {
		return -1, KK.any
	}
	lr, _ := kb.demand(f, ln.slot, .i)
	if lr < 0 {
		return -1, KK.any
	}
	r := kb.reg(.arr)
	if r < 0 {
		return -1, KK.any
	}
	e := if kb.rev_var > kb.lb && ar == kb.lregs[kb.rev_var - kb.lb - 1] { kb.rev_var } else { 0 }
	kb.emit5(.revpre, r, ar, lr, 0, e)
	return r, KK.arr
}

// lower_loop: a def whose body is a [?loop] — its names in registers written
// by each [continue] (an int, or an array), its body [?let]s over an [?if] of
// an int test whose arms end in a [break] or a [continue] (lower_tail). The
// run leaves by a guard before anything is answered and the tree runs the
// whole loop: nothing a caller holds is ever written (a turn's reversal is
// written in place only in an array an earlier turn of the same run made).
fn (mut kb KB) lower_loop(n &CN, f int, want KK) (int, KK) {
	// inl: a loop inside an [?if] arm's value (the def a call inlined) — it
	// answers an int in a register and the operations after it run
	inl := kb.ifroot
	if kb.slots || kb.hosted || n.slots.len == 0 || n.slots.len > 8 || n.kids.len != n.slots.len + 1
		|| kb.lnum + n.slots.len > 30 {
		return kb.fail('a loop the kernel does not lower')
	}
	if inl {
		if kb.lexit || (want != .i && want != .any) {
			return kb.fail('a loop in a loop, or one read as no int')
		}
	} else if f != 0 || kb.depth != 0 || kb.k.ins.len != 0 || kb.looped {
		return kb.fail('a loop the kernel does not lower')
	}
	s_lslots := kb.lslots.clone()
	s_lregs := kb.lregs.clone()
	s_lkinds := kb.lkinds.clone()
	s_lhead := kb.lhead
	s_lb := kb.lb
	s_lres := kb.lres
	s_lends := kb.lends.clone()
	s_floor := kb.pfloor
	lb := kb.lnum
	kb.lnum += n.slots.len
	mut regs := []int{}
	mut kinds := []KK{}
	// fresh: the init's value register and its mov when the value is a join's
	// answer (an array this run made) — the loop's own once nothing else reads it
	mut fresh := []int{}
	for i in 0 .. n.slots.len {
		if n.slots[i] < 0 || n.slots[i] >= kb.frames[f].cd.nslots {
			return kb.fail('a slot outside the frame')
		}
		init := n.kids[i]
		v, kind := kb.lower(init, f, if init.k == .lit { KK.i } else { KK.arr })
		if v < 0 {
			return -1, KK.any
		}
		if kind != .i && kind != .arr {
			return kb.fail('a loop name that is no int and no array')
		}
		r := kb.reg(kind)
		if r < 0 {
			return -1, KK.any
		}
		if inl && kind == .arr {
			mut q := kb.k.ins.len - 1
			for q >= 0 && kb.k.ins[q].op == .jpc {
				q--
			}
			if q >= 0 && kb.k.ins[q].op == .join && kb.k.ins[q].a == v {
				fresh << v
				fresh << kb.k.ins.len
			}
		}
		kb.emit5(if kind == .i { KOp.mov_i } else { KOp.mov_n }, r, v, 0, 0, lb + i + 1)
		regs << r
		kinds << kind
	}
	for i in 0 .. n.slots.len {
		kb.binds[kb.frames[f].base + n.slots[i]] = KBind{
			st:   3
			kind: kinds[i]
			reg:  regs[i]
		}
	}
	kb.lslots = n.slots.clone()
	kb.lregs = regs.clone()
	kb.lkinds = kinds.clone()
	kb.lb = lb
	kb.lhead = kb.k.ins.len
	mut res := 0
	if inl {
		res = kb.reg(.i)
		if res < 0 {
			return -1, KK.any
		}
		kb.lexit = true
		kb.lres = res
		kb.lends = []int{}
		kb.pfloor = kb.frames[f].base
	} else {
		kb.looped = true
		kb.pfloor = 0
	}
	ok := kb.lower_tail(n.kids[n.kids.len - 1], f)
	if inl {
		for p in kb.lends {
			kb.k.ins[p].a = kb.k.ins.len
		}
		kb.lexit = false
	}
	kb.lslots = s_lslots.clone()
	kb.lregs = s_lregs.clone()
	kb.lkinds = s_lkinds.clone()
	kb.lhead = s_lhead
	kb.lb = s_lb
	kb.lres = s_lres
	kb.lends = s_lends.clone()
	kb.pfloor = s_floor
	if !ok {
		if kb.why == '' {
			kb.fail('a loop body the kernel does not lower')
		}
		return -1, KK.any
	}
	if !inl {
		return 0, KK.any
	}
	// a join's answer handed to the loop and read by nothing after: the
	// loop's own array from its first turn (the mov's d)
	for j := 0; j < fresh.len; j += 2 {
		mut alone := true
		for q in fresh[j + 1] + 1 .. kb.k.ins.len {
			if kins_reads_n(kb.k, kb.k.ins[q], fresh[j]) {
				alone = false
				break
			}
		}
		if alone {
			kb.k.ins[fresh[j + 1]].d = 1
		}
	}
	return res, KK.i
}

// kins_reads_n: the operation may read value register r (every operation the
// function does not know reads it)
fn kins_reads_n(k &CKernel, x KIns, r int) bool {
	match x.op {
		.arg_f, .arg_i, .arg_n, .const_f, .const_i, .fadd, .fsub, .fmul, .fdiv, .fsqrt, .fma, .fnma,
		.fms, .iadd, .isub, .imul, .imod, .imax, .imin, .i2f, .i2n, .mov_i, .br_i, .jmp, .decl,
		.ret_f, .join {
			return false
		}
		.aget_i, .alen, .jpc, .revpre, .mov_n {
			return x.b == r
		}
		.ret_i, .lend {
			return x.b == r + 1
		}
		.ret_n {
			return x.a == r
		}
		.mkrec {
			for j in 0 .. x.d {
				e := k.recs[x.c + j]
				if !e.isf && e.reg == r {
					return true
				}
			}
			return false
		}
		else {
			return true
		}
	}
}

// lower_join: a join of plain slices — `[$array:join ([$array:subarray A S L],
// …)]`, every piece the forwarder its native answers — as ONE operation (join,
// its pieces the jpc operations after it): fannkuch-redux's rotate
fn (mut kb KB) lower_join(n &CN, f int) (int, KK) {
	sq := n.kids[0]
	kb.jsl_ok = true
	cj := kb.resolve(n, f)
	kb.jsl_ok = false
	if isnil(cj) {
		return -1, KK.any
	}
	if !kb.fwd_ok(cj, 'arr-join', 1) {
		return kb.fail('a join the native would not answer')
	}
	mut ps := []int{}
	for p in sq.kids {
		kb.jsl_ok = true
		cp := kb.resolve(p, f)
		kb.jsl_ok = false
		if isnil(cp) {
			return -1, KK.any
		}
		if !kb.fwd_ok(cp, 'arr-subarray', 3) {
			return kb.fail('a join of slices the natives would not answer')
		}
		a, _ := kb.lower(p.kids[0], f, .arr)
		if a < 0 {
			return -1, KK.any
		}
		st, _ := kb.lower(p.kids[1], f, .i)
		if st < 0 {
			return -1, KK.any
		}
		ln, _ := kb.lower(p.kids[2], f, .i)
		if ln < 0 {
			return -1, KK.any
		}
		ps << a
		ps << st
		ps << ln
	}
	r := kb.reg(.arr)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.join, r, sq.kids.len, 0, 0)
	for j := 0; j < ps.len; j += 3 {
		kb.emit(.jpc, 0, ps[j], ps[j + 1], ps[j + 2])
	}
	return r, KK.arr
}

// lower_ifroot: a def whose body is an [?if] of an int test — each arm its own
// answer (a ret), or decl where the kernel does not lower it: a call that
// takes that arm leaves before anything is read and the tree runs the def
// (fannkuch-redux's tally: the leaf a kernel, the recursion the tree's)
fn (mut kb KB) lower_ifroot(n &CN, f int) (int, KK) {
	if kb.slots || kb.hosted || f != 0 || kb.depth != 0 || kb.k.ins.len != 0 || kb.looped
		|| kb.ifroot || n.kids.len != 3 {
		return kb.fail('an if the kernel does not lower')
	}
	c := n.kids[0]
	if c.k != .op || c.kids.len != 2 || !(c.op in [.eq, .ne, .lt, .le, .gt, .ge]) {
		return kb.fail('a test the kernel does not lower')
	}
	kb.ifroot = true
	a, _ := kb.lower(c.kids[0], f, .i)
	if a < 0 {
		return -1, KK.any
	}
	b, _ := kb.lower(c.kids[1], f, .i)
	if b < 0 {
		return -1, KK.any
	}
	cmp := match c.op {
		.eq { 0 }
		.ne { 1 }
		.lt { 2 }
		.le { 3 }
		.gt { 4 }
		else { 5 }
	}
	br := kb.k.ins.len
	kb.emit(.br_i, a, b, cmp, 0)
	t1 := kb.lower_rarm(n.kids[1], f)
	kb.k.ins[br].d = kb.k.ins.len
	t2 := kb.lower_rarm(n.kids[2], f)
	if !t1 && !t2 {
		return kb.fail('an if with no arm the kernel lowers (${kb.awhy})')
	}
	kb.looped = true
	return 0, KK.any
}

// lower_rarm: one arm of the root [?if] with its ret; false (and a decl in its
// place) when the kernel does not lower it
fn (mut kb KB) lower_rarm(n &CN, f int) bool {
	saved := kb.binds.clone()
	nfr := kb.frames.len
	chk := kb.chk.clone()
	s0 := kb.k.ins.len
	ncd := kb.k.cds.len
	r, kind := kb.lower(n, f, .any)
	mut ok := r >= 0 && kb.why == '' && kind != .seq && kb.k.ins.len < kernel_max_ins - 1
	if ok {
		for b in kb.binds {
			if b.must && b.st != 3 {
				ok = false
				break
			}
		}
	}
	if ok {
		for q in s0 .. kb.k.ins.len {
			if kb.k.ins[q].op in [.aput_open, .scan_gt, .scat, .ret_i, .ret_f, .ret_n] {
				// a put chain, a scan and an appended text are a fold step's
				// (their owners are judged at the kernel's end); a root loop's
				// ret is no arm's
				ok = false
				break
			}
		}
	}
	if ok {
		kb.emit(match kind {
			.i { KOp.ret_i }
			.f { KOp.ret_f }
			else { KOp.ret_n }
		}, r, 0, 0, 0)
	} else {
		kb.k.ins = kb.k.ins[..s0].clone()
		kb.k.cds = kb.k.cds[..ncd].clone()
		kb.awhy += if kb.why != '' { '[${kb.why}]' } else { '[an arm of a fold step, or a binding unread]' }
		kb.why = ''
		kb.rev_var = 0
		kb.jsl_ok = false
		kb.lexit = false
		kb.emit(.decl, 0, 0, 0, 0)
	}
	kb.binds = saved.clone()
	kb.frames = kb.frames[..nfr].clone()
	kb.chk = chk.clone()
	return ok
}

// force_pending lowers every binding the tree has evaluated by now and the
// kernel has not (a [?let]'s value read later, or in one arm only): before a
// branch and before a [continue]'s values, so no operation of an arm is one
// another arm reads and no read of a loop name follows its write
fn (mut kb KB) force_pending() bool {
	for ix in kb.pfloor .. kb.binds.len {
		if kb.binds[ix].st == 2 && kb.binds[ix].must {
			kb.binds[ix].st = 4
			r, kind := kb.lower(kb.binds[ix].n, kb.binds[ix].f, .any)
			if r < 0 {
				return false
			}
			kb.binds[ix].st = 3
			kb.binds[ix].kind = kind
			kb.binds[ix].reg = r
		}
	}
	return true
}

// lower_arm: one arm of a loop body's [?if] — what it binds and lowers is its
// own (the bindings stand after it as they stood before)
fn (mut kb KB) lower_arm(n &CN, f int) bool {
	saved := kb.binds.clone()
	nfr := kb.frames.len
	chk := kb.chk.clone()
	if !kb.lower_tail(n, f) {
		return false
	}
	for ix in kb.pfloor .. kb.binds.len {
		if kb.binds[ix].must && kb.binds[ix].st != 3 {
			kb.fail('a binding or an argument the body never reads')
			return false
		}
	}
	kb.binds = saved.clone()
	kb.frames = kb.frames[..nfr].clone()
	kb.chk = chk.clone()
	return true
}

// lower_tail: a loop body in tail position — every path ends the turn
fn (mut kb KB) lower_tail(n &CN, f int) bool {
	if kb.k.ins.len >= kernel_max_ins {
		kb.fail('the body is longer than a kernel')
		return false
	}
	match n.k {
		.let_ {
			if n.own || n.kids.len == 0 || n.slots.len != n.kids.len - 1 {
				kb.fail('a let the kernel does not lower')
				return false
			}
			for i in 0 .. n.slots.len {
				if n.slots[i] < 0 || n.slots[i] >= kb.frames[f].cd.nslots {
					kb.fail('a slot outside the frame')
					return false
				}
				ix := kb.frames[f].base + n.slots[i]
				if kb.binds[ix].st != 0 {
					kb.fail('a name bound twice')
					return false
				}
				kb.binds[ix] = KBind{
					st:   2
					n:    n.kids[i]
					f:    f
					must: true
				}
			}
			return kb.lower_tail(n.kids[n.kids.len - 1], f)
		}
		.if_ {
			if n.kids.len != 3 {
				kb.fail('an if the kernel does not lower')
				return false
			}
			c := n.kids[0]
			if c.k != .op || c.kids.len != 2 || !(c.op in [.eq, .ne, .lt, .le, .gt, .ge]) {
				kb.fail('a test the kernel does not lower')
				return false
			}
			a, _ := kb.lower(c.kids[0], f, .i)
			if a < 0 {
				return false
			}
			b, _ := kb.lower(c.kids[1], f, .i)
			if b < 0 {
				return false
			}
			if !kb.force_pending() {
				return false
			}
			cmp := match c.op {
				.eq { 0 }
				.ne { 1 }
				.lt { 2 }
				.le { 3 }
				.gt { 4 }
				else { 5 }
			}
			br := kb.k.ins.len
			kb.emit(.br_i, a, b, cmp, 0)
			if !kb.lower_arm(n.kids[1], f) {
				return false
			}
			kb.k.ins[br].d = kb.k.ins.len
			return kb.lower_arm(n.kids[2], f)
		}
		.brk {
			if n.kids.len != 1 {
				kb.fail('a break the kernel does not lower')
				return false
			}
			r, kind := kb.lower(n.kids[0], f, if kb.lexit { KK.i } else { KK.any })
			if r < 0 {
				return false
			}
			// a number answered: the loop's own array, dead now, is the
			// thread's spare (b its register + 1, c its name's number + 1) —
			// a value that is no array too, once the run finds it a number
			// (an item read: ret_n asks kernel_imm)
			mut sb := 0
			mut sc := 0
			if kind == .i || kind == .f || kind == .val {
				for i, lk in kb.lkinds {
					if lk == .arr {
						sb = kb.lregs[i] + 1
						sc = kb.lb + i + 1
						break
					}
				}
			}
			if kb.lexit {
				// an inlined loop: the count in the loop's answer register,
				// on to the operation after the loop
				if kind != .i {
					kb.fail('an inlined loop that answers no int')
					return false
				}
				kb.lends << kb.k.ins.len
				kb.emit5(.lend, 0, sb, sc, kb.lres, r)
				return true
			}
			kb.emit(match kind {
				.i { KOp.ret_i }
				.f { KOp.ret_f }
				else { KOp.ret_n }
			}, r, sb, sc, 0)
			return true
		}
		.cont {
			if n.kids.len != kb.lslots.len || n.slots != kb.lslots {
				kb.fail('a continue the kernel does not lower')
				return false
			}
			if !kb.force_pending() {
				return false
			}
			// the values in registers of their own, then the names written: the
			// array values last, and the last of them — when no other value
			// reads its name — may be the name's own array reversed in place
			// (every other read of that array, under any name, is before it)
			mut order := []int{}
			for i in 0 .. n.kids.len {
				if kb.lkinds[i] != .arr {
					order << i
				}
			}
			for i in 0 .. n.kids.len {
				if kb.lkinds[i] == .arr {
					order << i
				}
			}
			mut tmp := []int{len: n.kids.len}
			mut own := []int{len: n.kids.len}
			for oi, i in order {
				kid := n.kids[i]
				kind := kb.lkinds[i]
				mut alone := kind == .arr && oi == order.len - 1
				if alone {
					for j, o in n.kids {
						mut gets := []&CN{}
						mut conts := []&CN{}
						if j != i && !cn_ru_walk(o, n.slots[i], true, mut gets, mut conts) {
							alone = false
						}
					}
				}
				s0 := kb.k.ins.len
				kb.rev_var = if alone { kb.lb + i + 1 } else { 0 }
				r, k2 := kb.lower(kid, f, kind)
				kb.rev_var = 0
				if r < 0 {
					return false
				}
				if k2 != kind {
					kb.fail('a loop name of two kinds')
					return false
				}
				for j, lr in kb.lregs {
					if j != i && kb.lkinds[j] == kind && lr == r {
						kb.fail('a loop name handed to another')
						return false
					}
				}
				// in place only as the value's last operation, its answer
				last := kb.k.ins.len - 1
				for q in s0 .. kb.k.ins.len {
					if kb.k.ins[q].op == .revpre && kb.k.ins[q].e != 0
						&& !(q == last && kb.k.ins[q].a == r) {
						kb.k.ins[q].e = 0
					}
				}
				tmp[i] = r
				own[i] = if last >= s0 && kb.k.ins[last].op == .revpre && kb.k.ins[last].a == r
					&& kb.k.ins[last].e == kb.lb + i + 1 {
					1
				} else {
					0
				}
			}
			for i in 0 .. tmp.len {
				kb.emit5(if kb.lkinds[i] == .i { KOp.mov_i } else { KOp.mov_n }, kb.lregs[i], tmp[i],
					0, own[i], kb.lb + i + 1)
			}
			kb.emit(.jmp, kb.lhead, 0, 0, 0)
			return true
		}
		else {
			kb.fail('a loop body the kernel does not lower (${n.k})')
			return false
		}
	}
}

// lower_put: `[$array:put A I V]`, A itself a put written in place any number
// of times: the innermost array's items are copied once into the kernel's put
// buffer, each put writes its position there in the order the tree makes them
// (innermost first), and one new array is made of the buffer — what
// arr_native_put answers put by put, without the arrays between
fn (mut kb KB) lower_put(n &CN, clp &Closure, f int, want KK) (int, KK) {
	if want != .any && want != .val && want != .arr {
		return kb.fail('an array read as another kind')
	}
	mut chain := []&CN{}
	mut cur := unsafe { n }
	mut cc := unsafe { clp }
	for {
		if cur.kids.len != 3 || cc.builtin_name != '' || !kb.fwd_ok(cc, 'arr-put', 3) {
			return kb.fail('a put the native would not answer')
		}
		chain << cur
		k0 := cur.kids[0]
		if k0.k != .call_d || chain.len >= 8 {
			break
		}
		nc := scope_closure_ptr(kb.frames[f].ds, k0.name)
		if isnil(nc) || nc.builtin_name != '' || nc.fwd_native() != 'arr-put' {
			break
		}
		rc := kb.resolve(k0, f)
		if isnil(rc) {
			return -1, KK.any
		}
		cur = k0
		cc = rc
	}
	// every operand of every put first (the innermost put's first, as the tree
	// evaluates them), then the writes: a record literal's values are lowered
	// here and the record made at its write, so every read is made before the
	// first write (a fold's accumulator may be written in place, run_kernel)
	mut pix := []int{cap: chain.len}
	mut pv := []int{cap: chain.len}
	mut psite := []int{cap: chain.len}
	mut pcnt := []int{cap: chain.len}
	mut all_recs := true
	for j := chain.len - 1; j >= 0; j-- {
		c := chain[j]
		ix, _ := kb.lower(c.kids[1], f, .i)
		if ix < 0 {
			return -1, KK.any
		}
		vk := c.kids[2]
		if vk.k == .map_ && map_lowers(vk) {
			si := kb.map_shape(vk)
			if si < 0 {
				return -1, KK.any
			}
			off := kb.lower_map_values(vk, f)
			if off < 0 {
				return -1, KK.any
			}
			pix << ix
			pv << off
			psite << si
			pcnt << vk.kids.len
			continue
		}
		v, _ := kb.lower(vk, f, .val)
		if v < 0 {
			return -1, KK.any
		}
		all_recs = false
		pix << ix
		pv << v
		psite << -1
		pcnt << 0
	}
	base, _ := kb.lower(chain[chain.len - 1].kids[0], f, .arr)
	if base < 0 {
		return -1, KK.any
	}
	r := kb.reg(.arr)
	if r < 0 {
		return -1, KK.any
	}
	open := kb.k.ins.len
	kb.emit(.aput_open, 0, base, open + 1, pix.len)
	for j in 0 .. pix.len {
		if psite[j] >= 0 {
			kb.emit5(.mkrec_at, 0, psite[j], pv[j], pcnt[j], pix[j])
		} else {
			kb.emit(.aput_set, 0, 0, pix[j], pv[j])
		}
	}
	kb.emit(.aput_close, r, base, 0, 0)
	kb.k.puts = true
	kb.puts << KPut{
		open: open
		base: base
		res:  r
		recs: all_recs
	}
	return r, KK.arr
}

// lower_builtin: `[$sqrt X]` over a float — the builtin's answer for one
// (math.sqrt, a NaN for a negative operand), its name unshadowed in the scope
// (CRun.name_shadowed, stricter: any binding of the name refuses)
fn (mut kb KB) lower_builtin(n &CN, f int, want KK) (int, KK) {
	ds := kb.frames[f].ds
	if isnil(ds) || n.name in ds.closures || n.name in ds.bindings {
		return kb.fail('a builtin name the scope binds (${n.name})')
	}
	if kb.hosted && n.name !in kb.k.bnames {
		kb.k.bnames << n.name
	}
	if n.op == .b_count && n.kids.len == 1 && want == .i {
		// `[$count A]` of a plain array, read as an int (a slice's length)
		kb.note_scope(ds)
		a, _ := kb.lower(n.kids[0], f, .arr)
		if a < 0 {
			return -1, KK.any
		}
		r := kb.reg(.i)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.alen, r, a, 0, 0)
		return r, KK.i
	}
	if (n.name == 'max' || n.name == 'min') && n.kids.len == 1 && n.kids[0].k == .seq
		&& n.kids[0].c.kinds.len == 0 && n.kids[0].kids.len >= 2 && n.kids[0].kids.len <= 8
		&& (want == .i || (want == .any && kb.ifroot)) {
		// `[$max (A, B, …)]` of ints (exec_minmax_seq's int answer)
		kb.note_scope(ds)
		mut acc := -1
		for kid in n.kids[0].kids {
			v, _ := kb.lower(kid, f, .i)
			if v < 0 {
				return -1, KK.any
			}
			if acc < 0 {
				acc = v
				continue
			}
			r := kb.reg(.i)
			if r < 0 {
				return -1, KK.any
			}
			kb.emit(if n.name == 'max' { KOp.imax } else { KOp.imin }, r, acc, v, 0)
			acc = r
		}
		return acc, KK.i
	}
	if n.op == .b_mod && n.kids.len == 2 && (want == .i || want == .any) {
		// `[% A B]` of two ints (exec_call_b's int lane)
		kb.note_scope(ds)
		a, _ := kb.lower(n.kids[0], f, .i)
		if a < 0 {
			return -1, KK.any
		}
		b, _ := kb.lower(n.kids[1], f, .i)
		if b < 0 {
			return -1, KK.any
		}
		r := kb.reg(.i)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.imod, r, a, b, 0)
		return r, KK.i
	}
	if n.op == .b_concat && n.kids.len == 2 && concat_jfat_at(n) < 0 && (want == .val || want == .any) {
		// `[$concat A B]` of two plain strings (builtin_concat's pair)
		kb.note_scope(ds)
		a, _ := kb.lower(n.kids[0], f, .val)
		if a < 0 {
			return -1, KK.any
		}
		b, _ := kb.lower(n.kids[1], f, .val)
		if b < 0 {
			return -1, KK.any
		}
		r := kb.reg(.val)
		if r < 0 {
			return -1, KK.any
		}
		kb.emit(.scat, r, a, b, 0)
		return r, KK.val
	}
	if n.op == .b_first && n.kids.len == 1 && n.kids[0].k == .for_ && (want == .val || want == .any) {
		kb.note_scope(ds)
		return kb.lower_first(n.kids[0].fr, f)
	}
	if n.name != 'sqrt' || n.kids.len != 1 || (want != .f && want != .any) {
		return kb.fail('a builtin the kernel does not lower (${n.name})')
	}
	kb.note_scope(ds)
	x, _ := kb.lower(n.kids[0], f, .f)
	if x < 0 {
		return -1, KK.any
	}
	r := kb.reg(.f)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.fsqrt, r, x, 0, 0)
	return r, KK.f
}

// lower_cast: `[cast X :float]`, X an int (cast_to_float's int lane: the int as
// a float)
fn (mut kb KB) lower_cast(n &CN, f int, want KK) (int, KK) {
	if (want != .f && want != .any) || n.kids.len != 1 || n.v.nkind != .scalar_node
		|| n.v.skind != .atom_type || !n.v.is_string() || n.v.string_value() != 'float' {
		return kb.fail('a cast the kernel does not lower')
	}
	x, _ := kb.lower(n.kids[0], f, .i)
	if x < 0 {
		return -1, KK.any
	}
	r := kb.reg(.f)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.i2f, r, x, 0, 0)
	return r, KK.f
}

// lower_first: `[$first [?for [in ($p, $x) SRC] [where [> $p R]] [take 1]
// [yield $x]]]` — fasta's draw: the second item of the first pair of SRC (a
// slot) whose first item, a float, exceeds R. One scan over the source's
// items (exec_for_xb's first item, read off the run: for_plain_items, the pair
// rule of a gen_pair step, the filter over two floats); a source, a pair or a
// probability of another kind, and no pair past R, leave the run.
fn (mut kb KB) lower_first(fr &CFor, f int) (int, KK) {
	// [$first F] reads F under a prefix bound of one yield that is not the
	// empty one (ptake 1, for_prefix_bind) beside the [take 1] written: the
	// scan answers a plain string letter alone, never an empty yield
	if isnil(fr) || fr.steps.len != 2 || fr.take != 1 || (fr.ptake != -1 && fr.ptake != 1)
		|| fr.nbar != 0 || isnil(fr.yield) {
		return kb.fail('a comprehension the kernel does not lower (steps ${if isnil(fr) { -1 } else { fr.steps.len }}, take ${if isnil(fr) { i64(-9) } else { fr.take }}, prefix ${if isnil(fr) { i64(-9) } else { fr.ptake }})')
	}
	if fr.yform != .sequence || fr.oform != .sequence {
		return kb.fail('a comprehension that answers no sequence (${fr.yform}, ${fr.oform})')
	}
	g := fr.steps[0]
	w := fr.steps[1]
	if g.kind != .gen_pair || !isnil(g.skip) || !isnil(g.chunk) || g.slots.len != 2 || isnil(g.expr)
		|| (g.expr.k != .local && kb.free_slot(g.expr, f) < 0) || w.kind != .filter || isnil(w.expr) || w.expr.k != .op
		|| w.expr.op != .gt || w.expr.kids.len != 2 || w.expr.kids[0].k != .local
		|| w.expr.kids[0].slot != g.slots[0] || fr.yield.k != .local || fr.yield.slot != g.slots[1]
		|| g.slots[0] == g.slots[1] {
		return kb.fail('a comprehension that is not a first pair past a float (${g.kind} ${g.slots.len} slots, ${w.kind})')
	}
	// the pair's two names are the scan's own: nothing else of the kernel reads
	// their slots
	for s in g.slots {
		if s < 0 || s >= kb.frames[f].cd.nslots {
			return kb.fail('a slot outside the frame')
		}
		ix := kb.frames[f].base + s
		if kb.binds[ix].st > 1 {
			return kb.fail('a pair name bound twice')
		}
		kb.binds[ix] = KBind{}
	}
	src, _ := kb.demand(f, g.expr.slot, .seq)
	if src < 0 {
		return -1, KK.any
	}
	lim, _ := kb.lower(w.expr.kids[1], f, .f)
	if lim < 0 {
		return -1, KK.any
	}
	r := kb.reg(.val)
	if r < 0 {
		return -1, KK.any
	}
	kb.emit(.scan_gt, r, src, lim, 0)
	return r, KK.val
}

// kernel_append_ok: the kernel's answer is a record literal (y_pc) of the shape
// its argument record was checked for, the operation before it a scat whose
// left text is that argument's field at the position the scat's answer takes
// in the new record — `{seed: S, text: [$concat $line.text X]}` over $line —
// and nothing else names the argument (read only by field), its old text (read
// only by that scat) or the new text (kept only at that position). Then a fold
// that hands the answer back as that argument holds the only reference to the
// record and to the text's block a step made: the next step writes the record
// where it is and the text after its end (kernel_run's scat and mkrec).
fn (mut kb KB) kernel_append_ok() {
	mut k := kb.k
	if k.y_pc < 1 || k.puts {
		return
	}
	mk := k.ins[k.y_pc]
	sc := k.ins[k.y_pc - 1]
	if sc.op != .scat || sc.b == sc.c {
		return
	}
	mut fl := -1
	for pc, x in k.ins {
		if x.op == .fld_n && x.a == sc.b {
			fl = pc
		}
	}
	if fl < 0 {
		return
	}
	ra := k.ins[fl].b
	pos := k.ins[fl].c
	if ra !in kb.chk || kb.chk[ra] != mk.b || pos < 0 || pos >= mk.d {
		return
	}
	mut arg := -1
	for x in k.ins {
		if x.op == .arg_n && x.a == ra {
			arg = x.b
		}
	}
	if arg < 0 {
		return
	}
	for pc, x in k.ins {
		match x.op {
			.arg_n {
				if x.b == arg && x.a != ra {
					return
				}
			}
			.scat {
				if pc != k.y_pc - 1 && (x.b in [ra, sc.a, sc.b] || x.c in [ra, sc.a, sc.b]) {
					return
				}
				if pc == k.y_pc - 1 && x.c in [ra, sc.a] {
					return
				}
			}
			.scan_gt {
				if x.b in [ra, sc.a, sc.b] {
					return
				}
			}
			.ret_n {
				if x.a != mk.a {
					return
				}
			}
			.fld_n {
				// the old text read into a second register
				if x.b == ra && x.c == pos && pc != fl {
					return
				}
			}
			else {}
		}
	}
	for i, e in k.recs {
		if e.isf {
			continue
		}
		if e.reg == ra || e.reg == sc.b {
			return
		}
		if e.reg == sc.a && i != mk.c + pos {
			return
		}
	}
	if k.recs[mk.c + pos].isf || k.recs[mk.c + pos].reg != sc.a {
		return
	}
	k.ap_scat = k.y_pc - 1
	k.ap_rec = ra
}

// kernel_inplace_ok: the kernel's answer (register `res`) is a put chain over
// an argument's array, every value a record literal, and nothing but that chain
// and the gets keeps the array or a record read from it — the array's register
// is read only as the base of gets and of the chain, a got record's only as the
// base of field reads. Then a fold handing the answer back as that argument
// holds the only reference to the array and to the records the chain built.
fn (mut kb KB) kernel_inplace_ok(res int) {
	for p in kb.puts {
		if p.res != res || !p.recs {
			continue
		}
		mut arg := -1
		for x in kb.k.ins {
			if x.op == .arg_n && x.a == p.base && x.d == 1 {
				arg = x.b
			}
		}
		if arg < 0 {
			return
		}
		// the registers that name the array or a record of it
		mut held := []int{}
		held << p.base
		for x in kb.k.ins {
			if x.op == .aget && x.b == p.base {
				held << x.a
			}
		}
		for pc, x in kb.k.ins {
			match x.op {
				.arg_n {
					// the array's argument read into a second register
					if x.b == arg && x.a != p.base {
						return
					}
				}
				.aput_set {
					if x.d in held {
						return
					}
				}
				.aput_open {
					if pc != p.open && x.b in held {
						return
					}
				}
				.ret_n {
					if x.a in held {
						return
					}
				}
				else {}
			}
		}
		for e in kb.k.recs {
			if !e.isf && e.reg in held {
				return
			}
		}
		kb.k.ip_arg = arg
		kb.k.ip_open = p.open
		return
	}
}

// build_kernel lowers `root` — cd's body, its inputs the call's arguments, or
// (slots) a node of it, its inputs the run's slots — over ds; nil when it is
// outside the tier
fn build_kernel(cd &CompiledDef, ds &Scope, root &CN, slots bool, hosted bool, mut env MatchEnv) &CKernel {
	mut kb := KB{
		k:     &CKernel{
			ds:    unsafe { ds }
			state: voidptr(env.state)
			agen:  env.state.module_alias_gen
			hosted: hosted
		}
		env:   unsafe { &env }
		slots: slots
		hosted: hosted
	}
	kb.note_scope(ds)
	f := kb.new_frame(cd, ds)
	ninputs := if slots { cd.nslots } else { cd.nparam }
	for i in 0 .. ninputs {
		kb.binds[i] = KBind{
			st:  1
			arg: i
		}
	}
	r, kind := kb.lower(root, f, .any)
	if r >= 0 {
		for b in kb.binds {
			if b.must && b.st != 3 {
				kb.fail('a binding or an argument the body never reads')
				break
			}
		}
	}
	if r >= 0 && kb.why == '' && !kb.looped {
		if kind == .i {
			kb.fail('an int answer')
		} else {
			if kind != .f && kb.k.ins.len > 0 && kb.k.ins[kb.k.ins.len - 1].op == .mkrec
				&& kb.k.ins[kb.k.ins.len - 1].a == r {
				kb.k.y_pc = kb.k.ins.len - 1
			}
			kb.emit(if kind == .f { KOp.ret_f } else { KOp.ret_n }, r, 0, 0, 0)
			kb.kernel_inplace_ok(r)
			kb.kernel_append_ok()
		}
	}
	what := if slots { '${cd.sname}/${cd.nparam} (a ${root.k} site)' } else { '${cd.sname}/${cd.nparam}' }
	if kb.why != '' || r < 0 || kb.k.ins.len > kernel_max_ins {
		if kernel_trace {
			eprintln('cx-kernel: ${what} stays on the tree: ${kb.why}')
		}
		return unsafe { nil }
	}
	if kernel_trace {
		if kb.awhy != '' {
			eprintln('cx-kernel: ${what} leaves one arm to the tree: ${kb.awhy}')
		}
		eprintln('cx-kernel: ${what} lowered: ${kb.k.ins.len} operations, ${kb.k.nf} float, ${kb.k.ni} int, ${kb.k.nn} value registers, ${kb.k.cds.len} defs inlined, in-place argument ${kb.k.ip_arg}')
	}
	return kb.k
}

// kernel_holds: every scope the kernel resolved a name in stands where it stood
@[inline]
fn kernel_holds(k &CKernel, env &MatchEnv) bool {
	if k.state != voidptr(env.state) || k.agen != env.state.module_alias_gen {
		return false
	}
	for s in k.scopes {
		if s.ds.gen != s.gen || s.ds.closures.len != s.clen {
			return false
		}
	}
	return true
}

// kernel_for answers the kernel of slot `ks` (a def's, or a site's of cd) over
// ds as the scopes stand, building it when `ready`; nil when it stays on the tree
fn kernel_for(ks &KSlot, cd &CompiledDef, ds &Scope, root &CN, slots bool, ready bool, hosted bool, mut env MatchEnv) &CKernel {
	head := unsafe { &CKernel(C.atomic_load_ptr(voidptr(&ks.kern))) }
	mut k := unsafe { head }
	mut depth := 0
	for !isnil(k) {
		if voidptr(k.ds) == voidptr(ds) && k.hosted == hosted && kernel_holds(k, env) {
			return k
		}
		depth++
		k = k.next
	}
	if ks.no || !ready {
		return unsafe { nil }
	}
	// a kernel over this scope that no longer holds (the scope took a write)
	// is replaced when it is the newest; any other is kept beside the new one
	stale_head := !isnil(head) && voidptr(head.ds) == voidptr(ds)
	if (depth >= kernel_chain_max && !stale_head) || ks.builds >= kernel_builds_max {
		return unsafe { nil }
	}
	mut nk := build_kernel(cd, ds, root, slots, hosted, mut env)
	if g_kernel_probe {
		C.atomic_fetch_add_u64(voidptr(&g_kernel_builds), 1)
	}
	unsafe {
		mut m := &KSlot(ks)
		if isnil(nk) {
			m.no = true
			return nil
		}
		m.builds++
		nk.next = if stale_head { head.next } else { head }
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.kern))
		}
		C.atomic_store_ptr(voidptr(&m.kern), voidptr(nk))
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.kern))
		}
	}
	return nk
}

// kernel_env_ok: the conditions of a kernel run that are the process's and the
// evaluation's — native code answers no call, no strict or budgeted run
@[inline]
fn kernel_env_ok(env &MatchEnv) bool {
	$if wasm32_emcc ? {
		// the wasm build's compiled tree runs as before: the tier is not yet
		// read there (its linear-stack budget, cx_stack_guard.c)
		return false
	}
	return !(kernel_env_off || g_kernel_off || !native_is_off() || isnil(env.state)
		|| env.state.strict || native_strict_on || !isnil(env.eval_budget) || g_fwd_native_off)
}

// kernel_entry_env_ok is kernel_env_ok for the def-entry site alone
// (run_kernel, https://github.com/cx-home/cx-core-code/issues/342): with the
// native tier on, run_compiled_y asks native_try first and comes here only when
// it answered none (no unit for this def at this call: not hot yet, a build
// pending, declined, or a flat def `cx run` keeps off native), and a kernel
// answer notes the def's answer as the tree's run does (native_note), so the
// unit is still learned. Never inside a native extent (a native unit's host
// call into the evaluator, cx_native_ext). The five in-run sites keep
// kernel_env_ok: a kernel inlines callee defs that never reach their own
// native_try.
@[inline]
fn kernel_entry_env_ok(env &MatchEnv) bool {
	$if wasm32_emcc ? {
		return false
	}
	return !(kernel_env_off || g_kernel_off || isnil(env.state) || env.state.strict
		|| native_strict_on || !isnil(env.eval_budget) || g_fwd_native_off
		|| C.cx_native_ext() != 0)
}

// kernel_done counts a kernel run's end: an answer (the def's run and its
// inlined defs', as their compiled runs are counted) or a guard
@[inline]
fn kernel_done(k &CKernel, ok bool) {
	unsafe {
		mut m := &CKernel(k)
		if ok {
			// a kernel is shared by every thread that runs its def: a write each
			// run puts its line in every core's way (fannkuch-redux's flips under
			// [par 28], https://github.com/cx-home/cx-core-code/issues/297) — the
			// count stops where kernel_tired's ratio no longer needs it
			if m.oks < kernel_oks_cap {
				m.oks++
			}
		} else {
			C.atomic_fetch_add_u64(voidptr(&m.bails), 1)
		}
	}
	if ok {
		for c in k.cds {
			cd_count(c, true)
		}
	}
	if g_kernel_probe {
		if ok {
			C.atomic_fetch_add_u64(voidptr(&g_kernel_runs), 1)
		} else {
			C.atomic_fetch_add_u64(voidptr(&g_kernel_bails), 1)
		}
	}
}

// kernel_tired: the kernel leaves by a guard too often to be worth asking
@[inline]
// kernel_oks_cap: CKernel.oks counts no further (kernel_done): past it a kernel
// is tired only after kernel_oks_cap / 16 bails
const kernel_oks_cap = u64(1) << 20

fn kernel_tired(k &CKernel) bool {
	return k.bails > 8 && k.bails * 16 > k.oks
}

// run_kernel answers a call of cd over ds from its kernel, or none — and the
// caller (run_compiled_y) runs the def on the tree: no kernel for the def, a
// run native code may answer, a strict or budgeted run, or a guard inside the
// kernel (before anything is answered; the kernel has no effect to undo)
fn run_kernel(cd &CompiledDef, ds &Scope, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if cd.ks.no || isnil(ds) || !kernel_entry_env_ok(env) || cd.bind || cd.impure || cd.effectful
		|| isnil(cd.root) {
		return none
	}
	if !native_is_off() && (cd.root.jsl || (!isnil(g_ru_arg) && g_ru_arg_cd == voidptr(cd))) {
		// with the native tier on the kernel stands aside where the tree has
		// its own lever (https://github.com/cx-home/cx-core-code/issues/342,
		// design-core341a 07:22): a join of slices (cd.root.jsl, its pieces
		// written at their final size) and a [continue]'s callee handed its
		// argument block to write in place (g_ru_arg) — the tree runs them
		// as before the kernel ran with the tier on
		return none
	}
	ready := C.atomic_load_u64(voidptr(&cd.runs)) >= kernel_min_runs
	k := kernel_for(&cd.ks, cd, ds, cd.root, false, ready, false, mut env)
	if isnil(k) || kernel_tired(k) {
		return none
	}
	if k.cds.len > 0 && !native_is_off() {
		// with the native tier on no kernel run swallows another def's
		// native try: a kernel that inlined a def leaves the call to the tree,
		// whose call of the callee is tried and noted
		// (https://github.com/cx-home/cx-core-code/issues/342)
		return none
	}
	// lever 4b (https://github.com/cx-home/cx-core-code/issues/297): the
	// caller handed this call an argument block held by nothing but the
	// argument (a fresh rotation passed straight to fannkuch-redux's flips) —
	// taken here, by this call alone (a run the kernel leaves goes on without
	// it, so no later call of the def reads it)
	mut own := unsafe { voidptr(nil) }
	if !isnil(g_ru_arg) && g_ru_arg_cd == voidptr(cd) {
		own = g_ru_arg
		g_ru_arg = unsafe { nil }
	}
	v, ok := kernel_exec(k, unsafe { &cx.Node(args.data) }, unsafe { nil })
	if !ok && v.is_int() {
		// decl: the call takes the arm the kernel does not lower — no guard
		return none
	}
	kernel_done(k, ok)
	if !ok {
		return none
	}
	cd_count(cd, true)
	if !isnil(own) && (v.is_int() || v.is_float() || v.is_bool() || kernel_rec_imm(v)) {
		// a kernel writes no block it was given and keeps nothing: once it
		// answers a number (or a record whose values are numbers: tally's
		// leaf) the owned block is dead — the caller puts it back in the
		// thread's spare table (exec_call_d_args), where the next rotation's
		// join writes its answer (ru_spare_fit), no new array
		for a in args {
			if a.is_array_node() && a.array_id() == own {
				g_ru_arg_dead = own
				break
			}
		}
	}
	return v
}

// site_kernel answers the kernel of node `n` of the def this run runs — a
// [?reduce]'s step, a comprehension's [yield] — its inputs the run's slots; nil
// when the node stays on the tree. A plain run only: no capture, not hosted by
// the walker's frame, no effect log (the names a site reads are the defining
// scope's, as a def's kernel reads them).
fn (mut r CRun) site_kernel(n &CN, mut env MatchEnv) &CKernel {
	return r.site_kernel_x(n, false, mut env)
}

// site_kernel_x is site_kernel; with hosted_ok a walker-hosted run is asked too
// (fasta's draw when its lines go to a writing step: the fold over a line's
// letters is hosted by the walker, which makes the write) — its kernel reads
// the run's free names as slots (kernel_hosted_fill), filled here, once a call
// cn_ks_no: the node as a kernel site is refused — marked so (ks.no), or of a
// kind that never lowers (only map_, op, call_d and let_ do). The kind is read
// on each ask in place of marking ks.no on the node, which would make it a
// cold record of its own (CN.c, step B of https://github.com/cx-home/cx-core-code/issues/425);
// every reader that asked ks.no asks this, so a yield or a fold step of such a
// kind is refused from its first run as it was from its second before.
@[inline]
fn cn_ks_no(n &CN) bool {
	return n.c.ks.no || n.k !in [.map_, .op, .call_d, .let_]
}

fn (mut r CRun) site_kernel_x(n &CN, hosted_ok bool, mut env MatchEnv) &CKernel {
	// an effectful run (eff_ok: its call_e calls are made and logged) is asked
	// too: a site that lowers holds no call at all, so its kernel makes no
	// effect, and a guard leaves before anything is answered or written
	// a [?fn]'s run with a capture (the fold step that hands its line to a
	// writing step, run compiled: exec_call_l_eff's caller) is asked as a
	// hosted run is: its free names are read into their slots first
	// (kernel_hosted_fill — the capture, then the scope), and the kernel is
	// built as a hosted run's (no def call inlined)
	cd := if r.hosted { r.kcd } else { r.cd }
	capd := !r.hosted && !isnil(r.cap)
	if cn_ks_no(n) || (r.hosted && !hosted_ok) || (capd && !hosted_ok) || isnil(cd)
		|| isnil(r.ds) || !kernel_env_ok(env) || r.slots.len != cd.nslots {
		return unsafe { nil }
	}
	// a site that may lower takes its record at its first ask, published by
	// one pointer store as chit / phit are: a [par] worker that races it
	// builds a record of its own, and the losing one's count is dropped
	mut m := unsafe { &CN(n) }
	mut kc := m.cold()
	ready := kc.ks.seen >= u8(kernel_min_runs)
	if !ready {
		kc.ks.seen++
	}
	k := kernel_for(&kc.ks, cd, r.ds, n, true, ready, r.hosted || capd, mut env)
	if isnil(k) || kernel_tired(k) {
		return unsafe { nil }
	}
	if (r.hosted || capd) && !r.kernel_hosted_fill(k, mut env) {
		return unsafe { nil }
	}
	return k
}

// kernel_hosted_fill: before a hosted run's kernel runs — every builtin name
// the kernel took for unshadowed has no binding in the evaluating frame
// (stricter than CRun.name_shadowed: any binding refuses), and every free name
// it reads is in its slot, read as exec_node's .free arm reads it (once a run:
// what it names cannot change under the run). false: the tree runs the step.
fn (mut r CRun) kernel_hosted_fill(k &CKernel, mut env MatchEnv) bool {
	if r.hosted {
		for nm in k.bnames {
			if env.bind_ptr(nm) != unsafe { nil } {
				return false
			}
		}
	}
	if !isnil(r.cap) {
		// a capture under a builtin's name is not the builtin
		for nm in k.bnames {
			if !isnil(unsafe { r.cap.value_ptr(nm) }) {
				return false
			}
		}
	}
	for fr in k.frees {
		s := fr.slot
		if s >= r.slots.len {
			return false
		}
		if s < 64 {
			bit := u64(1) << u64(s)
			if r.fmask & bit != 0 {
				continue
			}
			v, c := r.free_read(fr.name, mut env)
			if c != .val {
				return false
			}
			r.slots[s] = v
			r.fmask |= bit
		} else {
			if r.fset.len <= s {
				return false
			}
			if r.fset[s] {
				continue
			}
			v, c := r.free_read(fr.name, mut env)
			if c != .val {
				return false
			}
			r.slots[s] = v
			r.fset[s] = true
		}
	}
	return true
}

// kernel_node_ok: a value read as any kind — never an element (an err is one;
// a compiled call over an err argument and a [?let] of one bail to the walker)
// or a lazy record
@[inline]
fn kernel_node_ok(v cx.Node, d int) bool {
	if d == 1 {
		return v.nkind == .array_node
	}
	if d == 2 {
		return v.map_is_shaped()
	}
	if d == 3 {
		return true
	}
	return !(v.is_element() || v.is_lazy_record() || v.is_native_held())
}

// kernel_ptr: a node's payload pointer (a record's ShapedMap, an array's
// ArrayNode — the union's first word, as exec_node reads an int's payload),
// for a register whose kind its producer checked
@[inline]
fn kernel_ptr(v &cx.Node) voidptr {
	return unsafe { *(&voidptr(voidptr(&v.u))) }
}

// kernel_arr_items: the items of an array register whose kind its producer
// checked — the ArrayNode's own (the payload pointer read as kernel_ptr reads
// it), or an inline array's block (cx.mk_array_inline: no ArrayNode behind the
// payload, https://github.com/cx-home/cx-core-data/issues/99)
@[inline]
fn kernel_arr_items(v &cx.Node) []cx.Node {
	if v.flags & cx.node_flag_inline != 0 {
		return v.array_items()
	}
	return unsafe { (&cx.ArrayNode(kernel_ptr(v))).items }
}

// kernel_yield_ok: the kernel's answer is one record its last operation makes,
// and the record in slot `slot` (a comprehension's item) is read only by field —
// never kept in the answer, never answered, never put — so the item's record may
// be the one the answer is written into (for_fold_try); asked once per kernel
fn kernel_yield_ok(k &CKernel, slot int) bool {
	if k.y_slot == slot {
		return true
	}
	if k.y_slot != -2 || k.y_pc < 0 || k.puts {
		return false
	}
	mut held := []int{}
	for x in k.ins {
		if x.op == .arg_n && x.b == slot {
			if x.d != 2 {
				unsafe {
					mut m := &CKernel(k)
					m.y_slot = -1
				}
				return false
			}
			held << x.a
		}
	}
	mut ok := held.len > 0
	for x in k.ins {
		match x.op {
			.aget, .aput_open, .aput_close {
				if x.b in held {
					ok = false
				}
			}
			.aput_set {
				if x.d in held {
					ok = false
				}
			}
			.ret_n {
				if x.a in held {
					ok = false
				}
			}
			.arg_f, .arg_i {
				if x.b == slot {
					ok = false
				}
			}
			else {}
		}
	}
	for e in k.recs {
		if !e.isf && e.reg in held {
			ok = false
		}
	}
	unsafe {
		mut m := &CKernel(k)
		m.y_slot = if ok { slot } else { -1 }
	}
	return ok
}

// kernel_rec_imm: a shaped record whose every value is a number, a bool or null
// (it holds no heap reference)
fn kernel_rec_imm(v cx.Node) bool {
	if !v.map_is_shaped() {
		return false
	}
	sm := v.shaped_map()
	n := sm.shape.keys.len
	vp := unsafe { &cx.Node(voidptr(sm.vals)) }
	for j in 0 .. n {
		if !kernel_imm(unsafe { vp[j] }) {
			return false
		}
	}
	return true
}

// kernel_spare_put keeps a loop's dead array as the thread's spare: nothing
// holds it or its records (exec_ru_fresh), every record's values are numbers
fn kernel_spare_put(b cx.Node) {
	ix := ru_spare_slot()
	// an array held as its items alone (cx.mk_array_inline) is never a spare: the
	// spare's writers write a one-block array through its ArrayNode
	if ix < 0 || !b.is_array_node() || b.flags & cx.node_flag_propagated != 0 || b.array_is_inline() {
		return
	}
	g_kf_spares[ix] = b
}

// kernel_spare_take answers the thread's spare for the copying put chain `x`
// (an aput_open, every write a mkrec_at) over `items` when it has their count,
// every position of the chain is inside it and no value written carries a
// propagated bit; the spare leaves the table. An empty Node otherwise.
@[direct_array_access]
fn kernel_spare_take(k &CKernel, x &KIns, items []cx.Node, ir &i64, nr &cx.Node) cx.Node {
	ix := ru_spare_slot()
	if ix < 0 || !g_kf_spares[ix].is_array_node() {
		return cx.Node{}
	}
	sp := g_kf_spares[ix]
	if sp.array_items().len != items.len {
		return cx.Node{}
	}
	for q in 0 .. x.d {
		y := unsafe { &k.ins[x.c + q] }
		p := unsafe { ir[y.e] }
		if y.op != .mkrec_at || p < 1 || p > items.len {
			return cx.Node{}
		}
		for j in 0 .. y.d {
			e := k.recs[y.c + j]
			if !e.isf && unsafe { nr[e.reg].flags } & cx.node_flag_propagated != 0 {
				return cx.Node{}
			}
		}
	}
	g_kf_spares[ix] = cx.Node{}
	return sp
}

// kernel_spare_fill makes the spare array `san` (its items `buf`) the copy of
// `items` a put chain `x` writes over: a position the chain writes keeps the
// spare's record (mkrec_at writes it in place); any other takes the source
// record's values into the spare's record when both have one shape and the
// values are numbers, else the source's item itself. Answers the positions
// whose record is the spare's own.
@[direct_array_access]
fn kernel_spare_fill(san &cx.ArrayNode, buf &cx.Node, items []cx.Node, blen int, k &CKernel, x &KIns, ir &i64) u32 {
	mut written := u32(0)
	for q in 0 .. x.d {
		y := unsafe { &k.ins[x.c + q] }
		written |= u32(1) << u32(unsafe { ir[y.e] } - 1)
	}
	mut mask := u32(0)
	for p in 0 .. blen {
		bit := u32(1) << u32(p)
		t := unsafe { buf[p] }
		own_rec := t.map_is_shaped() && t.flags & cx.node_flag_propagated == 0
		if written & bit != 0 {
			if own_rec {
				mask |= bit
			}
			continue
		}
		s := items[p]
		if own_rec && s.map_is_shaped() {
			ss := s.shaped_map()
			ts := t.shaped_map()
			if voidptr(ss.shape) == voidptr(ts.shape) && kernel_rec_imm(s) {
				nk := ss.shape.keys.len
				unsafe {
					mut tv := &cx.Node(voidptr(ts.vals))
					sv := &cx.Node(voidptr(ss.vals))
					for j in 0 .. nk {
						$if vgc_concurrent ? {
							if !kernel_imm(tv[j]) {
								vgc_wb_store_into(voidptr(tv))
							}
						}
						tv[j] = sv[j]
					}
				}
				mask |= bit
				continue
			}
		}
		$if vgc_concurrent ? {
			vgc_wb_store_into(voidptr(san))
		}
		unsafe {
			mut bp := &cx.Node(buf)
			bp[p] = s
		}
	}
	return mask
}

// for_fold_shape: `[?for-array [in $b [?reduce …]] [yield …]]` with nothing
// else — one generator over a fold, no bound, an array answer
fn for_fold_shape(f &CFor) bool {
	return f.steps.len == 1 && f.nbar == 0 && f.take < 0 && f.ptake < 0 && f.oform == .array
		&& f.yform == .sequence && !f.src_bind && f.steps[0].kind == .gen && isnil(f.steps[0].skip)
		&& isnil(f.steps[0].chunk) && !isnil(f.steps[0].expr) && f.steps[0].expr.k == .reduce
		&& f.steps[0].slots.len == 1 && !isnil(f.yield) && !cn_ks_no(f.yield)
}

// KForOwn: what for_fold_try left — its control, the fold's answer, whether the
// comprehension answered it in place (done); else the items already yielded
// (the answer's first `from` items stand in the fold's array; pend: one more
// yield made, not stored there)
struct KForOwn {
mut:
	ctl      CCtl = .val
	src      cx.Node
	done     bool
	from     int
	pend     cx.Node
	has_pend bool
}

// for_fold_try evaluates the fold of a comprehension of for_fold_shape. When
// the fold ended owning its array and the yield's kernel may write its record
// over the item's (kernel_yield_ok), every yield is written in the fold's array
// and that array is the comprehension's answer (done). A yield the kernel does
// not answer, or one that may not stand in the array (a propagated bit), ends
// that: for_fold_rest yields the rest as for_step does.
fn (mut r CRun) for_fold_try(f &CFor, mut env MatchEnv) KForOwn {
	st := unsafe { &f.steps[0] }
	src, cs, own := r.exec_reduce_own(st.expr, mut env)
	mut fo := KForOwn{
		ctl: cs
		src: src
	}
	if cs != .val || isnil(own.k) || !src.is_array_node() || src.array_id() != own.arr
		|| src.flags & cx.node_flag_propagated != 0 || r.hosted || !isnil(r.cap) {
		return fo
	}
	slot := st.slots[0]
	an := src.array_node()
	n := an.items.len
	if n == 0 || n >= cx.pvec_threshold {
		return fo
	}
	yk := r.site_kernel(f.yield, mut env)
	if isnil(yk) || !kernel_yield_ok(yk, slot) {
		return fo
	}
	fr := unsafe { &f64(C.alloca(usize(kernel_max_f + 1) * sizeof(f64))) }
	ir := unsafe { &i64(C.alloca(usize(kernel_max_i + 1) * sizeof(i64))) }
	nr := unsafe { &cx.Node(C.alloca(usize(kernel_max_n + 1) * sizeof(cx.Node))) }
	mut ip := unsafe { &cx.Node(an.items.data) }
	mut yo := KOwn{}
	mut mask := own.mask
	mut i := 0
	for i < n {
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			fo.ctl = .bail
			return fo
		}
		item := unsafe { ip[i] }
		r.slots[slot] = item
		bit := u32(1) << u32(i)
		yo.into = unsafe { nil }
		if mask & bit != 0 && item.map_is_shaped() {
			yo.into = voidptr(item.shaped_map())
		}
		yo.wrote = false
		kv, kok := kernel_run(yk, unsafe { &cx.Node(r.slots.data) }, unsafe { &yo }, fr, ir, nr)
		kernel_done(yk, kok)
		if !kok {
			break
		}
		if !yo.wrote {
			if !kv.map_is_shaped() || kv.flags & cx.node_flag_propagated != 0 {
				fo.pend = kv
				fo.has_pend = true
				break
			}
			$if vgc_concurrent ? {
				vgc_wb_store_into(voidptr(an))
			}
			unsafe {
				ip[i] = kv
			}
			mask |= bit
		}
		i++
	}
	fo.from = i
	if i < n {
		return fo
	}
	fo.done = true
	if g_kernel_probe {
		C.atomic_fetch_add_u64(voidptr(&g_kernel_forin), 1)
	}
	if !isnil(g_kf_cell) && g_kf_cell.cd == voidptr(r.cd) && !isnil(r.cd.root) && r.cd.root.k == .for_
		&& voidptr(r.cd.root.fr) == voidptr(f) {
		// the def's answer: an array nothing else holds; told to the [continue]
		// waiting for it when its records hold numbers alone
		mut imm := true
		for j in 0 .. n {
			if !kernel_rec_imm(unsafe { ip[j] }) {
				imm = false
				break
			}
		}
		unsafe {
			g_kf_cell.arr = cx.Node{}
			if imm {
				g_kf_cell.arr = src
			}
		}
	}
	return fo
}

// for_fold_rest is for_step's walk of the one generator of a comprehension
// for_fold_try did not answer, over the fold's answer it evaluated: the yields
// it made stand as the answer's first items, the rest are yielded here
fn (mut r CRun) for_fold_rest(f &CFor, fo &KForOwn, mut out []cx.Node, mut env MatchEnv) CCtl {
	st := unsafe { &f.steps[0] }
	src := fo.src
	mut from := fo.from
	if from > 0 || fo.has_pend {
		sitems := src.array_items()
		for j in 0 .. from {
			node_push(mut out, sitems[j])
		}
		if fo.has_pend {
			node_push(mut out, fo.pend)
			from++
		}
	} else if l := src.shaped_record_list() {
		return r.for_shaped_walk(f, 0, st, l, 0, mut out, mut env)
	}
	items := for_plain_items(src) or { return .bail }
	if out.len == 0 && out.cap < items.len && items.len > 16 {
		out = []cx.Node{cap: items.len}
	}
	for ii := from; ii < items.len; ii++ {
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			return .bail
		}
		r.slots[st.slots[0]] = items[ii]
		c := r.for_step(f, 1, mut out, mut env)
		if c != .val {
			return c
		}
		if r.for_done {
			return .val
		}
	}
	return .val
}

// kf_callee_ok: a [continue]'s call whose answer may be told fresh — a plain
// compiled def (no memo, no capture, no forward) whose body is a comprehension
fn kf_callee_ok(clp &Closure, cd &CompiledDef, env &MatchEnv) bool {
	return !isnil(cd) && !cd.bind && !cd.impure && !cd.effectful && !isnil(cd.root) && cd.root.k == .for_
		&& !isnil(cd.root.fr) && for_fold_shape(cd.root.fr) && !clp.is_memo && !clp.is_idempotent
		&& !clp.declared_impure && !clp.has_effects && clp.fwd_native() == ''
		&& clp.partial_target().len == 0 && clp.operator_head() == '' && clp.builtin_name == ''
		&& clp.captured_len() == 0 && isnil(env.eval_budget) && kernel_env_ok(env)
}

// exec_ru_fresh runs a reuse [continue]'s call (exec_ru_call; no get of the
// slot in the loop's body) of a def whose body is a comprehension over a fold.
// When the def's root comprehension answered its fold's own array, its records
// holding numbers alone (KFresh), the answer is held by nothing but this
// [continue]: the run remembers it as the slot's value (kf_node). When the
// slot's old value `b` was such an answer of this same [continue], it is dead
// now — the body read it only as this call's operand, the call's frames are
// gone, and the new answer holds nothing of it — and becomes the thread's spare.
fn (mut r CRun) exec_ru_fresh(n &CN, k &CN, b cx.Node, cd &CompiledDef, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	r.kf_cell = KFresh{
		cd: voidptr(cd)
	}
	saved := g_kf_cell
	g_kf_cell = unsafe { &r.kf_cell }
	v, c := r.exec_call_d_args(k, args, mut env)
	g_kf_cell = saved
	told := r.kf_cell.arr
	r.kf_cell = KFresh{}
	if c == .val && v.is_array_node() && told.is_array_node()
		&& v.array_id() == told.array_id() {
		if r.kf_key == voidptr(n) && r.kf_node.is_array_node() && b.is_array_node()
			&& b.array_id() == r.kf_node.array_id()
			&& b.array_id() != v.array_id() {
			kernel_spare_put(b)
		}
		r.kf_key = voidptr(n)
		r.kf_node = v
	} else {
		r.kf_key = unsafe { nil }
		r.kf_node = cx.Node{}
	}
	return v, c
}

// (The operations' arms below are in the order of how often n-body's pull runs
// them: the match compiles to a chain of compares.)
// kernel_exec runs a kernel's operations over its inputs `ap` (a call's
// arguments, or a run's slots). Its registers are this C frame's (the Node
// registers and the put buffer scanned as the stack is); nothing keeps them
// past the run. `own` (nil: none) is a fold's ownership record: a put chain
// over the array it names is written in place, and the array a copying run
// answers is noted in it (KOwn).
@[inline]
// kernel_join runs the join operation at pc (its b pieces the jpc operations
// after it; lower_join): the pieces' spans as jsl_span answers them, written
// in the thread's spare of that size (a loop's dead array) or in a new array.
// false leaves the run. A function of its own: its locals stay out of
// kernel_run's frame (n-body's step read 600 instructions more with the arm
// inside it).
@[direct_array_access; noinline]
fn kernel_join(k &CKernel, pc int, ir0 &i64, nr0 &cx.Node) bool {
	unsafe {
		ir := &i64(ir0)
		mut nr := &cx.Node(nr0)
		x := &k.ins[pc]
		mut total := 0
		mut prop := false
		for q in 0 .. x.b {
			y := &k.ins[pc + 1 + q]
			src := nr[y.b]
			n := src.array_items().len
			s := ir[y.c]
			l := ir[y.d]
			if n >= cx.pvec_threshold || s < 1 || s > i64(n) + 1 || l < 0 {
				return false
			}
			mut e := s - 1 + l
			if e > n {
				e = n
			}
			total += int(e - (s - 1))
			if src.flags & cx.node_flag_propagated != 0 {
				prop = true
			}
		}
		if total >= cx.pvec_threshold {
			return false
		}
		mut d := &cx.Node(nil)
		mut sp := cx.Node{}
		ix := ru_spare_slot()
		if ix >= 0 && !prop && g_kf_spares[ix].is_array_node() {
			sp = g_kf_spares[ix]
			san := sp.array_node()
			if san.items.len == total {
				d = &cx.Node(san.items.data)
				for q in 0 .. x.b {
					if nr[k.ins[pc + 1 + q].b].array_id() == voidptr(san) {
						d = &cx.Node(nil)
					}
				}
			}
		}
		insp := !isnil(d)
		if !insp {
			d = &cx.Node(C.alloca(usize(cx.pvec_threshold) * sizeof(cx.Node)))
		} else {
			$if vgc_concurrent ? {
				vgc_wb_store_into(voidptr(d))
			}
		}
		mut at := 0
		for q in 0 .. x.b {
			y := &k.ins[pc + 1 + q]
			items := nr[y.b].array_items()
			s := int(ir[y.c]) - 1
			mut e := s + int(ir[y.d])
			if e > items.len {
				e = items.len
			}
			p := &cx.Node(items.data)
			for j in s .. e {
				d[at] = p[j]
				at++
			}
		}
		if insp {
			g_kf_spares[ix] = cx.Node{}
			kreg_set(nr, x.a, sp)
			if g_kernel_probe {
				C.atomic_fetch_add_u64(voidptr(&g_kernel_spare), 1)
			}
		} else {
			kreg_set(nr, x.a, cx.mk_array_packed(frame_nodes(d, total)))
		}
	}
	return true
}

fn kernel_imm(v cx.Node) bool {
	return v.nkind == .scalar_node && (v.skind == .float_type || v.skind == .int_type
		|| v.skind == .bool_type || v.skind == .null_type)
}

fn kernel_exec(k &CKernel, ap &cx.Node, own &KOwn) (cx.Node, bool) {
	fr := unsafe { &f64(C.alloca(usize(k.nf + 1) * sizeof(f64))) }
	ir := unsafe { &i64(C.alloca(usize(k.ni + 1) * sizeof(i64))) }
	nr := unsafe { &cx.Node(C.alloca(usize(k.nn + 1) * sizeof(cx.Node))) }
	return kernel_run(k, ap, own, fr, ir, nr)
}

// kreg_set stores a kernel's node register. The registers are a stack block of
// the frame that runs the kernel (C.alloca in kernel_exec and the folds): a root
// the collector scans whole at every stop, never a heap object, so the store
// makes no edge a write barrier must record — @[vgc_no_wb] leaves out the gate
// V writes at every store through a raw pointer index
// (https://github.com/cx-home/v/issues/93). Only for those registers: a store
// into a heap block (a put buffer, a record's values) keeps its gate.
@[inline; vgc_no_wb]
fn kreg_set(nr0 &cx.Node, i int, v cx.Node) {
	unsafe {
		mut p := &cx.Node(nr0)
		p[i] = v
	}
}

// kblk_put stores a value of a record's block where kernel_run has already
// made the store's barrier by hand in the lines before the call —
// vgc_wb_store_into on the block, or none for a number written over a number
// (neither holds a heap reference). @[vgc_no_wb] leaves out the second gate V
// writes at a store through a raw pointer index
// (https://github.com/cx-home/v/issues/93). A caller that makes no barrier of
// its own writes the store out and keeps V's gate.
@[inline; vgc_no_wb]
fn kblk_put(vp0 &cx.Node, j int, w cx.Node) {
	unsafe {
		mut p := &cx.Node(vp0)
		p[j] = w
	}
}

// kernel_run is kernel_exec over registers its caller keeps (a fold makes them
// once for all its steps: the build zeroes every stack block it makes)
@[direct_array_access]
fn kernel_run(k &CKernel, ap &cx.Node, own &KOwn, fr0 &f64, ir0 &i64, nr0 &cx.Node) (cx.Node, bool) {
	mut fr := unsafe { &f64(fr0) }
	mut ir := unsafe { &i64(ir0) }
	mut nr := unsafe { &cx.Node(nr0) }
	// the put buffer of a copying put chain, made at its first use (a chain
	// written in place needs none)
	mut sbuf := unsafe { &cx.Node(nil) }
	mut buf := unsafe { sbuf }
	mut blen := 0
	mut inplace := false
	mut mask := u32(0)
	// spare / spared: a copying chain writing its copy into a loop's dead array
	mut spare := cx.Node{}
	mut spared := false
	// lown: the loop names (bit e-1) holding an array this run made; turns: the
	// [continue]s taken
	mut lown := u32(0)
	mut turns := 0
	nins := k.ins.len
	mut pc := -1
	for {
		pc++
		if pc >= nins {
			break
		}
		x := unsafe { &k.ins[pc] }
		unsafe {
			match x.op {
				.fld_f {
					v := (&cx.ShapedMap(kernel_ptr(&nr[x.b]))).vals[x.c]
					if v.nkind != .scalar_node || v.skind != .float_type {
						return cx.Node{}, false
					}
					fr[x.a] = crun_float_payload(v)
				}
				.fmul {
					fr[x.a] = fr[x.b] * fr[x.c]
				}
				.fld_n {
					v := (&cx.ShapedMap(kernel_ptr(&nr[x.b]))).vals[x.c]
					if (x.d != 0 || v.nkind != .scalar_node) && !kernel_node_ok(v, x.d) {
						return cx.Node{}, false
					}
					kreg_set(nr, x.a, v)
				}
				.fnma {
					fr[x.a] = fused_mul_add(-fr[x.b], fr[x.c], fr[x.d])
				}
				.fma {
					fr[x.a] = fused_mul_add(fr[x.b], fr[x.c], fr[x.d])
				}
				.fld_i {
					v := (&cx.ShapedMap(kernel_ptr(&nr[x.b]))).vals[x.c]
					if v.nkind != .scalar_node || v.skind != .int_type {
						return cx.Node{}, false
					}
					ir[x.a] = *(&i64(voidptr(&v.u)))
				}
				.fsub {
					fr[x.a] = fr[x.b] - fr[x.c]
				}
				.fadd {
					fr[x.a] = fr[x.b] + fr[x.c]
				}
				.chk_shape {
					sm := &cx.ShapedMap(kernel_ptr(&nr[x.b]))
					if voidptr(sm.shape) != voidptr(k.shapes[x.c]) {
						return cx.Node{}, false
					}
				}
				.aget {
					items := kernel_arr_items(&nr[x.b])
					i := ir[x.c]
					if i < 1 || i > items.len {
						return cx.Node{}, false
					}
					v := (&cx.Node(items.data))[i - 1]
					if !kernel_node_ok(v, x.d) {
						return cx.Node{}, false
					}
					kreg_set(nr, x.a, v)
				}
				.arg_n {
					v := ap[x.b]
					if !kernel_node_ok(v, x.d) {
						return cx.Node{}, false
					}
					kreg_set(nr, x.a, v)
				}
				.mkrec_at {
					p := ir[x.e]
					if p < 1 || p > blen {
						return cx.Node{}, false
					}
					sh := k.shapes[x.b]
					bit := u32(1) << u32(p - 1)
					mut done := false
					if inplace && mask & bit != 0 {
						old := buf[p - 1]
						if old.map_is_shaped() {
							sm := old.shaped_map()
							if voidptr(sm.shape) == voidptr(sh) {
								// a record this fold built, held by its array
								// alone: its fields written where they are
								mut vp := &cx.Node(voidptr(sm.vals))
								for j in 0 .. x.d {
									e := k.recs[x.c + j]
									w := if e.isf { cx.mk_float(fr[e.reg]) } else { nr[e.reg] }
									$if vgc_concurrent ? {
										// no barrier for a number over a number:
										// neither holds a heap reference
										if !(kernel_imm(w) && kernel_imm(vp[j])) {
											vgc_wb_store_into(voidptr(vp))
										}
									}
									kblk_put(vp, j, w)
								}
								done = true
							}
						}
					}
					if !done {
						m := cx.mk_shaped_map_block(sh)
						mut vp := m.block_vals()
						for j in 0 .. x.d {
							e := k.recs[x.c + j]
							mut w := cx.Node{}
							if e.isf {
								w = cx.mk_float(fr[e.reg])
							} else {
								w = nr[e.reg]
								if w.flags & (cx.node_flag_has_fn | cx.node_flag_compound) != 0 {
									// never in place: aput_open found no such value
									return cx.Node{}, false
								}
							}
							$if vgc_concurrent ? {
								vgc_wb_store_into(voidptr(vp))
							}
							kblk_put(vp, j, w)
						}
						rec := cx.mk_shaped_map_node(m)
						if inplace {
							$if vgc_concurrent ? {
								if spared {
									vgc_wb_store_into(spare.array_id())
								} else {
									vgc_wb_store_into(nr[k.ins[k.ip_open].b].array_id())
								}
							}
						}
						buf[p - 1] = rec
						if rec.flags & cx.node_flag_propagated == 0 {
							mask |= bit
						} else {
							mask &= ~bit
						}
					}
				}
				.const_f {
					fr[x.a] = k.fconst[x.b]
				}
				.fms {
					fr[x.a] = fused_mul_add(fr[x.b], fr[x.c], -fr[x.d])
				}
				.fdiv {
					if fr[x.c] == 0 {
						return cx.Node{}, false
					}
					fr[x.a] = fr[x.b] / fr[x.c]
				}
				.fsqrt {
					fr[x.a] = math.sqrt(fr[x.b])
				}
				.aput_open {
					items := nr[x.b].array_items()
					if items.len == 0 || items.len >= cx.pvec_threshold {
						return cx.Node{}, false
					}
					blen = items.len
					inplace = false
					mask = 0
					if !isnil(own) && pc == k.ip_open && own.k == voidptr(k) && own.arr == nr[x.b].array_id() {
						// the fold's own array: every guard of every write of
						// the chain before the first write. A value carrying a
						// propagated bit (an err inside, a function value) or
						// a position holding one would change the array's own
						// bits: this step copies, as the first did
						inplace = true
						for q in 0 .. x.d {
							y := &k.ins[x.c + q]
							p := ir[y.e]
							if y.op != .mkrec_at || p < 1 || p > blen {
								return cx.Node{}, false
							}
							if items[p - 1].flags & cx.node_flag_propagated != 0 {
								inplace = false
							}
							for j in 0 .. y.d {
								e := k.recs[y.c + j]
								if !e.isf && nr[e.reg].flags & cx.node_flag_propagated != 0 {
									inplace = false
								}
							}
						}
					}
					if !inplace && !isnil(own) && pc == k.ip_open && nr[x.b].flags & cx.node_flag_propagated == 0 {
						// a loop's dead array of this size (g_kf_spares): the
						// copy is written there
						spare = kernel_spare_take(k, x, items, ir, nr)
					}
					if inplace {
						buf = &cx.Node(items.data)
						mask = own.mask
					} else if spare.is_array_node() {
						san := spare.array_node()
						buf = &cx.Node(san.items.data)
						mask = kernel_spare_fill(san, buf, items, blen, k, x, ir)
						inplace = true
						spared = true
					} else {
						if isnil(sbuf) {
							sbuf = &cx.Node(C.alloca(usize(cx.pvec_threshold) * sizeof(cx.Node)))
						}
						buf = sbuf
						vmemcpy(buf, items.data, blen * int(sizeof(cx.Node)))
					}
				}
				.aput_close {
					if spared {
						kreg_set(nr, x.a, spare)
						mut o := &KOwn(own)
						o.k = voidptr(k)
						o.arr = spare.array_id()
						o.mask = mask
						spared = false
						spare = cx.Node{}
						if g_kernel_probe {
							C.atomic_fetch_add_u64(voidptr(&g_kernel_spare), 1)
						}
					} else if inplace {
						kreg_set(nr, x.a, nr[x.b])
						mut o := &KOwn(own)
						o.mask = mask
						if g_kernel_probe {
							C.atomic_fetch_add_u64(voidptr(&g_kernel_inplace), 1)
						}
					} else {
						res := cx.mk_array_packed(frame_nodes(buf, blen))
						kreg_set(nr, x.a, res)
						if !isnil(own) {
							mut o := &KOwn(own)
							if k.ip_open >= 0 && k.ins[k.ip_open].c + k.ins[k.ip_open].d == pc {
								o.k = voidptr(k)
								o.arr = res.array_id()
								o.mask = mask
							}
						}
					}
					inplace = false
				}
				.imul {
					a := ir[x.b]
					b := ir[x.c]
					if i64(i32(a)) == a && i64(i32(b)) == b {
						ir[x.a] = a * b
					} else {
						ir[x.a] = checked_mul_i64(a, b) or { return cx.Node{}, false }
					}
				}
				.iadd {
					a := ir[x.b]
					b := ir[x.c]
					s := i64(u64(a) + u64(b))
					if ((a ^ s) & (b ^ s)) < 0 {
						return cx.Node{}, false
					}
					ir[x.a] = s
				}
				.imod {
					y := ir[x.c]
					if y == 0 {
						return cx.Node{}, false
					}
					ir[x.a] = if y == -1 { i64(0) } else { ir[x.b] % y }
				}
				.i2f {
					fr[x.a] = f64(ir[x.b])
				}
				.i2n {
					kreg_set(nr, x.a, cx.mk_int(ir[x.b]))
				}
				.scan_gt {
					lim := fr[x.c]
					mut hit := false
					if !isnil(own) && !isnil(own.sc) {
						// the fold's table, judged once (KScan): its floats
						// in a row, each letter by its address
						sc := &KScan(own.sc)
						if isnil(sc.key) || sc.key != kernel_ptr(&nr[x.b])
							|| sc.src.nkind != nr[x.b].nkind {
							if !kernel_scan_fill(sc, nr[x.b]) {
								return cx.Node{}, false
							}
						}
						for j in 0 .. sc.n {
							if sc.p[j] > lim {
								kreg_set(nr, x.a, *(&cx.Node(sc.l[j])))
								hit = true
								break
							}
						}
						if !hit {
							return cx.Node{}, false
						}
						if g_kernel_probe {
							C.atomic_fetch_add_u64(voidptr(&g_kernel_scans), 1)
						}
						continue
					}
					items := for_plain_items(nr[x.b]) or { return cx.Node{}, false }
					for pr in items {
						if !pr.is_element() {
							return cx.Node{}, false
						}
						pe := pr.element()
						if (pe.name != seq_marker_name && pe.name != '') || pe.items.len != 2
							|| pe.attrs.len > 0 || pe.items[1].is_element() {
							return cx.Node{}, false
						}
						p := pe.items[0]
						if p.nkind != .scalar_node || p.skind != .float_type {
							return cx.Node{}, false
						}
						if crun_float_payload(p) > lim {
							lt := pe.items[1]
							if lt.nkind != .scalar_node || lt.skind != .string_type || lt.flags != 0 {
								return cx.Node{}, false
							}
							kreg_set(nr, x.a, lt)
							hit = true
							break
						}
					}
					if !hit {
						return cx.Node{}, false
					}
				}
				.scat {
					a := nr[x.b]
					b := nr[x.c]
					if a.nkind != .scalar_node || a.skind != .string_type || a.flags != 0
						|| b.nkind != .scalar_node || b.skind != .string_type || b.flags != 0 {
						return cx.Node{}, false
					}
					// plain strings (flags 0: no big or decimal image)
					sa := *(&string(voidptr(&a.u)))
					sb := *(&string(voidptr(&b.u)))
					if !isnil(own) && own.app && pc == k.ap_scat {
						// a fold's line (kernel_append_ok): the text's block is
						// one a step of this fold made, with room past its end —
						// the letters are written there; else a block with room
						mut o := &KOwn(own)
						nl := sa.len + sb.len
						if o.k == voidptr(k) && !isnil(o.rec) && o.rec == kernel_ptr(&nr[k.ap_rec])
							&& voidptr(sa.str) == o.buf && nl < o.cap {
							mut bp := &u8(o.buf)
							if sb.len == 1 {
								bp[sa.len] = sb.str[0]
							} else {
								vmemcpy(bp + sa.len, sb.str, sb.len)
							}
							bp[nl] = 0
							kreg_set(nr, x.a, cx.mk_string(tos(bp, nl)))
						} else {
							cap := if nl < 60 { 128 } else { 2 * (nl + 4) }
							mut nb := malloc_noscan(cap)
							vmemcpy(nb, sa.str, sa.len)
							vmemcpy(nb + sa.len, sb.str, sb.len)
							nb[nl] = 0
							kreg_set(nr, x.a, cx.mk_string(tos(nb, nl)))
							o.buf = voidptr(nb)
							o.cap = cap
						}
					} else {
						kreg_set(nr, x.a, cx.mk_string(sa + sb))
					}
				}
				.isub {
					a := ir[x.b]
					b := ir[x.c]
					s := i64(u64(a) - u64(b))
					if ((a ^ b) & (a ^ s)) < 0 {
						return cx.Node{}, false
					}
					ir[x.a] = s
				}
				.ret_n {
					if x.b > 0 && lown & (u32(1) << u32(x.c - 1)) != 0 && kernel_imm(nr[x.a]) {
						kernel_spare_put(nr[x.b - 1])
					}
					return nr[x.a], true
				}
				.ret_f {
					if x.b > 0 && lown & (u32(1) << u32(x.c - 1)) != 0 {
						kernel_spare_put(nr[x.b - 1])
					}
					return cx.mk_float(fr[x.a]), true
				}
				.mkrec {
					sh := k.shapes[x.b]
					if !isnil(own) && !isnil(own.into) && pc == k.y_pc {
						// a comprehension's yield over a record its fold built
						// (for_fold_try): of this shape and every value free of
						// a propagated bit, the fields are written where they are
						sm := &cx.ShapedMap(own.into)
						mut fits := voidptr(sm.shape) == voidptr(sh)
						if fits {
							for j in 0 .. x.d {
								e := k.recs[x.c + j]
								if !e.isf && nr[e.reg].flags & cx.node_flag_propagated != 0 {
									fits = false
								}
							}
						}
						if fits {
							mut vp := &cx.Node(voidptr(sm.vals))
							for j in 0 .. x.d {
								e := k.recs[x.c + j]
								w := if e.isf { cx.mk_float(fr[e.reg]) } else { nr[e.reg] }
								$if vgc_concurrent ? {
									if !(kernel_imm(w) && kernel_imm(vp[j])) {
										vgc_wb_store_into(voidptr(vp))
									}
								}
								kblk_put(vp, j, w)
							}
							mut o := &KOwn(own)
							o.wrote = true
							return cx.Node{}, true
						}
					}
					app := !isnil(own) && own.app && pc == k.y_pc && k.ap_scat >= 0
					if app && own.k == voidptr(k) && !isnil(own.rec) && own.rec == kernel_ptr(&nr[k.ap_rec]) {
						// the record the fold's last step made (chk_shape read
						// its shape: this literal's), held by the fold alone:
						// its fields written where they are
						mut fits := true
						for j in 0 .. x.d {
							e := k.recs[x.c + j]
							if !e.isf && nr[e.reg].flags & cx.node_flag_propagated != 0 {
								fits = false
							}
						}
						if fits {
							sm := &cx.ShapedMap(own.rec)
							mut vp := &cx.Node(voidptr(sm.vals))
							for j in 0 .. x.d {
								e := k.recs[x.c + j]
								w := if e.isf { cx.mk_float(fr[e.reg]) } else { nr[e.reg] }
								$if vgc_concurrent ? {
									if !(kernel_imm(w) && kernel_imm(vp[j])) {
										vgc_wb_store_into(voidptr(vp))
									}
								}
								kblk_put(vp, j, w)
							}
							if g_kernel_probe {
								C.atomic_fetch_add_u64(voidptr(&g_kernel_inplace), 1)
							}
							return nr[k.ap_rec], true
						}
					}
					m := rec_block(sh)
					mut vp := m.block_vals()
					for j in 0 .. x.d {
						e := k.recs[x.c + j]
						mut w := cx.Node{}
						if e.isf {
							w = cx.mk_float(fr[e.reg])
						} else {
							w = nr[e.reg]
							if w.flags & (cx.node_flag_has_fn | cx.node_flag_compound) != 0 {
								return cx.Node{}, false
							}
						}
						$if vgc_concurrent ? {
							vgc_wb_store_into(voidptr(vp))
						}
						kblk_put(vp, j, w)
					}
					kreg_set(nr, x.a, cx.mk_shaped_map_node(m))
					// the record slice: this thread's newest record (for_step
					// reads it when the kernel's answer is this record)
					g_rec_fresh = voidptr(m)
					if app {
						mut o := &KOwn(own)
						o.k = voidptr(k)
						o.rec = kernel_ptr(&nr[x.a])
					}
				}
				.arg_f {
					v := ap[x.b]
					if v.nkind != .scalar_node || v.skind != .float_type {
						return cx.Node{}, false
					}
					fr[x.a] = crun_float_payload(v)
				}
				.arg_i {
					v := ap[x.b]
					if v.nkind != .scalar_node || v.skind != .int_type {
						return cx.Node{}, false
					}
					ir[x.a] = *(&i64(voidptr(&v.u)))
				}
				.const_i {
					ir[x.a] = k.iconst[x.b]
				}
				.mov_i {
					ir[x.a] = ir[x.b]
				}
				.mov_n {
					kreg_set(nr, x.a, nr[x.b])
					if x.d != 0 {
						lown |= u32(1) << u32(x.e - 1)
					} else {
						lown &= ~(u32(1) << u32(x.e - 1))
					}
				}
				.aget_i {
					items := kernel_arr_items(&nr[x.b])
					i := ir[x.c]
					if i < 1 || i > items.len {
						return cx.Node{}, false
					}
					v := (&cx.Node(items.data))[i - 1]
					if v.nkind != .scalar_node || v.skind != .int_type || v.flags != 0 {
						return cx.Node{}, false
					}
					ir[x.a] = *(&i64(voidptr(&v.u)))
				}
				.br_i {
					a := ir[x.a]
					b := ir[x.b]
					t := match x.c {
						0 { a == b }
						1 { a != b }
						2 { a < b }
						3 { a <= b }
						4 { a > b }
						else { a >= b }
					}
					if !t {
						pc = x.d - 1
					}
				}
				.jmp {
					turns++
					if turns > kernel_loop_turns || g_signal_pending != 0 {
						return cx.Node{}, false
					}
					pc = x.a - 1
				}
				.ret_i {
					if x.b > 0 && lown & (u32(1) << u32(x.c - 1)) != 0 {
						kernel_spare_put(nr[x.b - 1])
					}
					return cx.mk_int(ir[x.a]), true
				}
				.decl {
					return cx.mk_int(0), false
				}
				.lend {
					if x.b > 0 && lown & (u32(1) << u32(x.c - 1)) != 0 {
						kernel_spare_put(nr[x.b - 1])
						lown &= ~(u32(1) << u32(x.c - 1))
					}
					ir[x.d] = ir[x.e]
					pc = x.a - 1
				}
				.alen {
					ir[x.a] = kernel_arr_items(&nr[x.b]).len
				}
				.imax {
					ir[x.a] = if ir[x.b] >= ir[x.c] { ir[x.b] } else { ir[x.c] }
				}
				.imin {
					ir[x.a] = if ir[x.b] <= ir[x.c] { ir[x.b] } else { ir[x.c] }
				}
				.jpc {}
				.join {
					if !kernel_join(k, pc, ir, nr) {
						return cx.Node{}, false
					}
					pc += x.b
				}
				.revpre {
					src := nr[x.b]
					items := src.array_items()
					n := items.len
					ln := ir[x.c]
					if n >= cx.pvec_threshold || ln < 1 || ln > n {
						return cx.Node{}, false
					}
					mut p := &cx.Node(items.data)
					if x.e > 0 && lown & (u32(1) << u32(x.e - 1)) != 0 {
						// the loop's own array (a turn of this run made it and
						// the loop's register alone holds it): reversed where
						// it is
						mut i := 0
						mut j := int(ln) - 1
						$if vgc_concurrent ? {
							mut imm := true
							for q in 0 .. int(ln) {
								if !kernel_imm(p[q]) {
									imm = false
								}
							}
							if !imm {
								vgc_wb_store_into(voidptr(p))
							}
						}
						for i < j {
							t := p[i]
							p[i] = p[j]
							p[j] = t
							i++
							j--
						}
						kreg_set(nr, x.a, src)
						if g_kernel_probe {
							C.atomic_fetch_add_u64(voidptr(&g_kernel_inplace), 1)
						}
					} else {
						// the copy: in the thread's spare of this size (an array
						// a loop's run ended owning: kernel_spare_put), else new
						mut made := false
						ix := ru_spare_slot()
						if ix >= 0 && src.flags & cx.node_flag_propagated == 0
							&& g_kf_spares[ix].is_array_node() {
							sp := g_kf_spares[ix]
							san := sp.array_node()
							if san.items.len == n && voidptr(san) != src.array_id() {
								mut d := &cx.Node(san.items.data)
								$if vgc_concurrent ? {
									mut imm := true
									for q in 0 .. n {
										if !kernel_imm(p[q]) {
											imm = false
										}
									}
									if !imm {
										vgc_wb_store_into(voidptr(d))
									}
								}
								for q in 0 .. int(ln) {
									d[q] = p[int(ln) - 1 - q]
								}
								if n > int(ln) {
									vmemcpy(d + int(ln), p + int(ln), (n - int(ln)) * int(sizeof(cx.Node)))
								}
								g_kf_spares[ix] = cx.Node{}
								kreg_set(nr, x.a, sp)
								made = true
								if g_kernel_probe {
									C.atomic_fetch_add_u64(voidptr(&g_kernel_spare), 1)
								}
							}
						}
						if !made {
							if isnil(sbuf) {
								sbuf = &cx.Node(C.alloca(usize(cx.pvec_threshold) * sizeof(cx.Node)))
							}
							for q in 0 .. int(ln) {
								sbuf[q] = p[int(ln) - 1 - q]
							}
							if n > int(ln) {
								vmemcpy(sbuf + int(ln), p + int(ln), (n - int(ln)) * int(sizeof(cx.Node)))
							}
							kreg_set(nr, x.a, cx.mk_array_packed(frame_nodes(sbuf, n)))
						}
					}
				}
				.aput_set {
					i := ir[x.c]
					if i < 1 || i > blen {
						return cx.Node{}, false
					}
					buf[i - 1] = nr[x.d]
					mask &= ~(u32(1) << u32(i - 1))
				}
			}
		}
	}
	return cx.Node{}, false
}
