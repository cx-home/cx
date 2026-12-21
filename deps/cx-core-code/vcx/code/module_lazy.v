@[has_globals]
module code

import cx
import os
import sync
import sync.stdatomic

// cx-core-code#145 (lever 1 of the fannkuch-redux memory cell): a bundled
// module's defs are built lazily. ensure_module_scope used to parse every def
// body, build its native forward and compile it at `[?lib]`, and a program
// calls a few of a module's defs, so most of that load was for defs that never
// ran. A lazy def's closure carries the cheap fields read from its DefNode
// and one LazyDef; its body, native forward and compiled form are built on
// the first read through body(), fwd_native() or compiled(), once per def,
// shared by every copy of the closure value in every scope and env table
// (the copies share the LazyDef pointer). The build is under the LazyDef's
// one lock (lazy_def_mu) and published with an atomic store, so `[par]` workers that first
// call the same def build it once and all read the same Closure.
@[heap]
pub struct LazyDef {
	mod  &Module = unsafe { nil }
	name string
	ds   &Scope = unsafe { nil }
mut:
	// forced: the built closure, published by an atomic store. A pointer field,
	// not a u64, so the collector traces it (a u64 hid it and the build was
	// collected under a live def). It is read and written with POINTER-width
	// atomics (atomic_load_ptr / atomic_store_ptr): a 64-bit load or store of
	// it is wrong where a pointer is 4 bytes — on wasm32 the load read the
	// pointer plus the next 4 bytes (a nil def read as forced, `array.get` of
	// an empty body) and the store wrote 8 bytes over the field's neighbour
	// (the playground's 15 refusals after U7).
	forced &Closure = unsafe { nil }
	// compiled (cx-core-code#142 lever 5): a program `[?def]`'s compiled form,
	// built on its first read through Closure.compiled (a LazyDef with no
	// module is that def's: its body and every other field are built at the
	// def, only the compile waits) and published as forced is;
	// lazy_def_no_compile when the body is outside the compiled subset.
	compiled &CompiledDef = unsafe { nil }
	// body (cx-core-code#142 lever 6): a program `[?def]`'s body AST, parsed at
	// its first read through Closure.body() from body_src at body_at (the def
	// checked the same parse where it loaded, so every refusal is still the
	// load's) and published as forced is; nil until then. The AST was ~7 KB a
	// def, held for defs a program never calls.
	body &LazyBody = unsafe { nil }
	// calls (cx-core-code#368 C1): a forced module def's reads of its compiled
	// form before it was built — the heat count (module_def_heat). Its
	// compiled form is published in `compiled`, as a program def's is.
	calls u64
pub:
	// pending: the LazyDef of a module scope's value for its defs not looked up
	// yet (scope_pending_entry): it names no def
	pending bool
	body_src string
	// body_bin (cx-core-code#179 piece 3): a built executable's program def's
	// body image (program_payload.v), decoded at its first read in place of
	// parsing body_src; empty otherwise
	body_bin []u8
	body_at  cx.Position
	// shash: the def's text hashed where it loads (def_text_hash; the
	// compile, at its first call, has no text of a lever-2 program's def):
	// the key of its learned answer shape in the native cache (change 15)
	shash u64
}

// LazyBody is a lazy program def's parsed body, behind one pointer so it is
// published by one atomic store.
@[heap]
struct LazyBody {
	body []cx.ProgramNode
}

// lazy_def_no_compile is a program def's published compile when its body is
// outside the compiled subset (compile_def answered nil).
const lazy_def_no_compile = &CompiledDef{}

// def_compile_lazy_ok: a program `[?def]` whose compile waits for its first
// call — one compile_def_if_pure would compile (pure, no effects, not
// idempotent, not memo, compiled defs on). The others keep their nil.
fn def_compile_lazy_ok(def cx.DefNode) bool {
	return !compiled_defs_off && def.purity != .impure_ && !def.has_effects
		&& !def.is_idempotent && !def.is_memo
}

// lazy_def_mu serializes the first build of every lazy def: a build is once per
// def and short, and one lock for all of them keeps a mutex out of each def.
const lazy_def_mu = sync.new_mutex()

// module_def_lazy_ok: the defs built lazily — a bundled module's (a writer's
// module file keeps its eager CXER0212 body refusal at import), not a
// self-builtin forward (registered as the builtin), not a command, not
// idempotent and not a compensation (their eager build reads the def's
// command metadata and its target at `[?lib]`).
fn module_def_lazy_ok(mod &Module, def cx.DefNode) bool {
	if lazy_module_defs_off {
		return false
	}
	// a built executable's own module is a text its build parsed in full
	// (cx-private#1934 lever 12): its defs are built lazily as a bundled
	// module's are, each body parsed at its place in the file (force)
	// a path-form module this cx checked whole before (cx-core-code#378,
	// mod.path_checked) is built lazily too: its bytes passed the load-time
	// check and every body parse of that earlier load
	if module_is_writer_file(mod.name) && !mod.path_checked
		&& !module_is_build_payload(mod.name, mod.source) {
		return false
	}
	// cx-core-code#378 P4: a plain command (effects, not idempotent, no
	// compensation) is built lazily too — its command metadata and its
	// contract check move to its first force (LazyDef.force; every reader of
	// cmd_meta goes through Closure.command_meta)
	// a command that fails its contract check (an unknown capability, pure
	// with [effects]) stays eager: the eager build refuses it at [?lib] with
	// its typed error, which a lazy build could only raise as a panic at its
	// first force (REVIEW-378 R5)
	if def.has_effects {
		if _ := command_contract_check_local(&def) {
			return false
		}
	}
	return (!def.has_effects || !lazy_commands_off) && !def.is_idempotent
		&& def.compensates.len == 0
}

// module_head_has_effects answers whether compacted module MOD's def NAME is a
// command by its head (false when it has none)
fn module_head_has_effects(mod &Module, name string) bool {
	h := mod.heads[name] or { return false }
	return h.has_effects
}

// lazy_commands_off: CX_LAZY_COMMANDS=0 builds a module's commands eagerly at
// [?lib] (the A/B arm of the cx-core-code#378 P4 row).
const lazy_commands_off = os.getenv('CX_LAZY_COMMANDS') == '0'

// command_meta answers a command closure's metadata — a lazy command's is
// built at its first force (cx-core-code#378 P4); nil for a def that is no
// command.
pub fn (c &Closure) command_meta() &CommandMeta {
	if !isnil(c.cmd_meta) || !c.has_effects || isnil(c.lazy) || isnil(c.lazy.mod) {
		return c.cmd_meta
	}
	mut l := unsafe { c.lazy }
	return l.force().cmd_meta
}

// lazy_module_defs_off: CX_LAZY_MODULE_DEFS=0 builds every module def eagerly
// (the A/B arm of the #145 rows).
const lazy_module_defs_off = os.getenv('CX_LAZY_MODULE_DEFS') == '0'
// lazy_trace: CX_LAZY_TRACE=1 names each lazy def as it is built (stderr).
const lazy_trace = os.getenv('CX_LAZY_TRACE') == '1'

// module_def_heat (cx-core-code#368 C1): a lazy module def's compiled form is
// built at its module_def_heat-th read through Closure.compiled — when the def
// is hot — not when it is first forced. A forced def carried its compiled form
// at once: 18.6 KB of the 33 KB a def, ~5.8 MB of a connector walk's live set,
// for ~180 of 312 forced defs that run once (design-core368a, addendum 4: the
// line is call 64; at 4,096 most of the trunk connector's hot defs, at one or
// two calls a page, never compiled). Native units follow the compiled form.
// CX_DEF_HEAT=<n> moves the line (the curve's arms); 0 builds the form at force,
// as before. A run whose native tier signs a def at its first calls builds the
// form at force too (native_heat_at_force): `cx build --native`'s training run
// (CX_NATIVE_EMIT) links only the defs that ran native, so a def called once
// (the entry definition, a pkg library's defs) left out of the image at the
// heat line; the executable it links (native_aot) and CX_NATIVE=sync run a
// def's linked function from its first calls; CX_NATIVE_STRICT reads a def
// still on the walker as a fallback (`--native-only`'s check).
const module_def_heat = if os.getenv('CX_DEF_HEAT') != '' {
	u64(os.getenv('CX_DEF_HEAT').int())
} else if native_heat_at_force {
	u64(0)
} else {
	u64(64)
}

// module_def_lazy_closure is a lazy def's closure: every field a call reads
// before the body, from the def's LazyHead (module_compact.v), with the body,
// the native forward and the compiled form left to the LazyDef.
fn module_def_lazy_closure(name string, lh &LazyHead, mod &Module, s &Scope) Closure {
	return Closure{
		params:          lh.params
		is_variadic:     lh.is_variadic
		param_specs:     lh.param_specs
		defining_scope:  s
		returns_type:    lh.returns_type
		has_effects:     lh.has_effects
		ext:             lh.ext
		declared_impure: lh.declared_impure
		is_memo:         lh.is_memo
		lazy:            &LazyDef{
			mod:  unsafe { mod }
			name: name
			ds:   unsafe { s }
		}
	}
}

// scope_pending_entry is the one value every def of a module scope has in the
// scope's table until its first lookup (slice S4a of
// https://github.com/cx-home/cx-platform-connector/issues/61): the table is
// published complete — every name is there, its length never changes and it is
// never grown after (cx-private#1797, #1229) — and a def a program never reads
// costs its name and this pointer. A module of a kept image made a closure, a
// lazy record and a head for each (552 bytes), and the connector's graded run
// read 220 of 2,005 defs. An entry is read through closure_at / closure_ptr_at,
// which make the def's own at the first lookup; `name in table`, the length and
// the keys are read as they stand.
fn scope_pending_entry(mod &Module, s &Scope) &Closure {
	return &Closure{
		defining_scope: s
		lazy:           &LazyDef{
			mod:     unsafe { mod }
			ds:      unsafe { s }
			pending: true
		}
	}
}

// is_pending: C is a module scope's value for its defs not looked up yet
@[inline]
pub fn (c &Closure) is_pending() bool {
	return !isnil(c.lazy) && c.lazy.pending
}

// scope_entry_mu serializes the making of every entry. It is not lazy_def_mu: a
// compile under force (which holds lazy_def_mu) reads its siblings' closures,
// and so may make one.
const scope_entry_mu = sync.new_mutex()

// closure_at answers the closure of NAME in the table T — a module scope's def
// is made here at its first lookup, its head's parameters, specs and caps
// decoded from the module image (cx-private#2068) or its text (cx-core-code#378
// P3) — nil when T has no such name.
@[inline]
pub fn closure_at(t &map[string]&Closure, name string) &Closure {
	slot := unsafe { &voidptr(t.value_ptr(name)) }
	if isnil(slot) {
		return unsafe { nil }
	}
	p := unsafe { &Closure(C.atomic_load_ptr(voidptr(slot))) }
	if isnil(p.lazy) || !p.lazy.pending {
		return p
	}
	return scope_entry_make(p, name, slot)
}

// scope_entry_make makes def NAME's entry for the pending value P and publishes
// it in P's scope and in SLOT (a copy of the scope's table has its own slots),
// each by an atomic store with the collector's write barrier around it (the
// table predates the start-up epoch, as LazyDef.force's publish explains). One
// entry a def: every reader answers the scope's.
@[noinline]
fn scope_entry_make(p &Closure, name string, slot &voidptr) &Closure {
	mut mu := scope_entry_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	own := unsafe { &voidptr(p.defining_scope.closures.value_ptr(name)) }
	mut c := if isnil(own) {
		unsafe { &Closure(nil) }
	} else {
		unsafe { &Closure(C.atomic_load_ptr(voidptr(own))) }
	}
	if isnil(c) || c.is_pending() {
		c = scope_entry_new(p, name)
		if !isnil(own) {
			scope_slot_store(own, c)
		}
	}
	if voidptr(slot) != voidptr(own) {
		scope_slot_store(slot, c)
	}
	return c
}

fn scope_slot_store(slot &voidptr, c &Closure) {
	$if vgc_concurrent ? {
		vgc_wb_store(voidptr(slot))
	}
	C.atomic_store_ptr(voidptr(slot), voidptr(c))
	$if vgc_concurrent ? {
		vgc_wb_store(voidptr(slot))
	}
}

fn scope_entry_new(p &Closure, name string) &Closure {
	mod := p.lazy.mod
	if lazy_trace {
		eprintln('cx-lazy: head ${mod.name}:${name}')
	}
	t_head := start_trace_t()
	h := mod.def_head(name) or {
		panic('cx: def `${name}` of `${mod.name}` has no head (https://github.com/cx-home/cx-platform-connector/issues/61 S4a)')
	}
	c := if h.self_forward {
		&Closure{
			builtin_name:   name.clone()
			defining_scope: p.defining_scope
		}
	} else {
		&Closure{
			...module_def_lazy_closure(name.clone(), h.lazy_head(name), mod, p.defining_scope)
		}
	}
	start_trace_mark('def head', '${mod.name}:${name}', t_head)
	return c
}

// module_def_closure is a module def's closure built from its parsed body —
// the eager build at `[?lib]` and a lazy def's first read share it.
fn module_def_closure(name string, def cx.DefNode, body cx.ProgramNode, mod &Module, s &Scope) Closure {
	return module_def_closure_x(name, def, body, mod, s, false)
}

// module_def_closure_x is module_def_closure; with DEFER_COMPILE the closure
// carries no compiled form (a lazy def's, built at its heat: heat_compiled).
fn module_def_closure_x(name string, def cx.DefNode, body cx.ProgramNode, mod &Module, s &Scope, defer_compile bool) Closure {
	// the parameter names and specs, built once for the closure, its native
	// forward check and its compile (cx-core-code#124)
	pnames := def_param_names(def)
	pspecs := def_param_specs(def)
	return Closure{
		params:          pnames
		is_variadic:     def_is_variadic(def)
		param_specs:     pspecs
		body_:           [body]
		defining_scope:  s
		fwd_native_:     module_def_native_forward_specs(name, def, pspecs, body, mod)
		returns_type:    def.returns_type_source or { '' }
		has_effects:     def.has_effects
		ext:             closure_def_ext_nf(def_effect_caps(&def), module_def_native_first(name,
			def, pspecs, body, mod))
		// #780: carry the DECLARED purity, exactly as eval_def does at
		// the program-level registration site. Omitting it left every
		// module-defined def looking undeclared to the flag's
		// consumers — so validate.md §3.6's purity gate (an impure
		// `validate-with=` validator is a malformed schema, CXER1603)
		// refused a program-level impure validator and ADMITTED the
		// identical module-defined one: two registration sites, two
		// trust postures.
		declared_impure: def.purity == .impure_
		// gap-276 (RULED: GAPS-2): the `memo` modifier.
		is_memo:         def.is_memo
		// cx-private#2047: an impure def of a bundled module (cx-stdlib/,
		// cx-platform/: the effect wrappers env:argv, io:write-string, …) is
		// not compiled — its call from native code is the walker's own effect
		// call at an 'eff' site, and OUT never builds a unit for it at run time;
		// a program's own impure defs (its file and path modules) compile
		compiled_:       if defer_compile {
			unsafe { &CompiledDef(nil) }
		} else {
			module_def_compile(def, pnames, pspecs, body, mod, s)
		}
	}
}

// module_def_compile is a module def's compiled form (nil outside the subset).
fn module_def_compile(def cx.DefNode, pnames []string, pspecs []ParamSpec, body cx.ProgramNode, mod &Module, s &Scope) &CompiledDef {
	if (def.purity == .impure_ || def.has_effects) && module_source_is_platform(mod.name) {
		return unsafe { &CompiledDef(nil) }
	}
	return compile_def_if_pure_specs(def, pnames, pspecs, body, s)
}

// force answers the def's full closure, building it on the first call. A
// bundled module's def bodies are graded by its corpus, so a body that does
// not parse is a broken build, not a program's error.
fn (mut l LazyDef) force() &Closure {
	p := C.atomic_load_ptr(unsafe { voidptr(&l.forced) })
	if p != unsafe { nil } {
		return unsafe { &Closure(p) }
	}
	// cx-core-code#378 P2: the module's consts before its first def runs —
	// outside lazy_def_mu, as a const body forces the module's own defs
	scope_consts_force(l.ds)
	mut mu := lazy_def_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	q := C.atomic_load_ptr(unsafe { voidptr(&l.forced) })
	if q != unsafe { nil } {
		return unsafe { &Closure(q) }
	}
	if lazy_trace {
		eprintln('cx-lazy: force ${l.mod.name}:${l.name}')
	}
	t_force := start_trace_t()
	built0 := gc_thread_allocated() // https://github.com/cx-home/cx-core-code/issues/454
	_ = built0
	// a bundled module's def kept parsed beside its cached image by an earlier
	// run of this executable (module_body_image.v, cx-core-code#439): kept only
	// once its def passed the purity check below, on the same module text; its
	// own text is not read (cx-core-code#456)
	mut def := cx.DefNode{}
	mut kept_body := ?cx.Program(none)
	// a command's two addresses (its metadata's trust key and Tier-2 address),
	// kept in its record: its text is not read for them (cx-core-code#456)
	mut src_addr := ''
	mut code_addr := ''
	if k := module_def_kept_x(l.mod, l.name, pborn_copy_on()) {
		def = k.def
		kept_body = k.prog
		src_addr = k.src_addr
		code_addr = k.code_addr
	} else {
		def = l.mod.def_full(l.name) or {
			panic('cx: lazy module def `${l.name}` missing from module `${l.mod.name}` (cx-core-code#145)')
		}
	}
	// a heads-only module's def is purity-checked before its first run
	// (cx-private#1977); a bundled text that fails it is a broken build
	if kept_body == none {
		module_def_purity_check(l.mod, &def) or { panic('cx-err:CXER0233 ${err.msg()}') }
	}
	// a writer's file a built executable carries (cx-private#1934 lever 12)
	// parses the body at its place in the file, as the eager build does
	// (cx-private#1812 section 4), from the span start its head recorded at
	// load — one force never scans the file for every def's position (a
	// program calling all 300 defs of its module scanned it 300 times, and
	// read 0.6 MB more at its peak than the eager build); a bundled module
	// parses positionless
	start := if h := l.mod.heads[l.name] {
		h.start
	} else if !isnil(l.mod.rest) {
		// a def whose head stayed in the module image (HeadsRest)
		if rh := l.mod.rest.find(l.name) { rh.start } else { -1 }
	} else {
		-1
	}
	if def.has_effects && src_addr == '' {
		src_addr, code_addr = command_addrs(def.source or { '' })
	}
	// https://github.com/cx-home/v/issues/134 C1: the finished body is copied once into the
	// collector's born-permanent spans (born_body_copy) and the closure is built on that copy, so
	// no collection marks it again; what the parse and the build allocate and drop stays young
	born := pborn_copy_on()
	mut body_prog := kept_body or {
		module_def_body_parse_from(l.mod, def, start) or {
			panic('cx-err:CXER0212 [?lib] def `${l.name}` body parse: ${module_def_body_refusal(l.mod,
				def, err)}')
		}
	}
	if kept_body == none {
		module_def_body_keep(l.mod, def, body_prog, src_addr, code_addr)
		if born {
			if bp := born_body_copy(cx.emit_program_bin(body_prog)) {
				body_prog = bp
			}
		}
	}
	// https://github.com/cx-home/v/issues/134 C1: the closure built on the born body is born too —
	// its parameter names and specs, its native forward and the Closure record are kept as long as
	// the def, and a young closure was the larger part of what a later collection still traced of
	// a forced def (module_def_born_copy_test row a: +155 of +310 KB over 200 defs). Not when the
	// closure carries its compiled form (module_def_heat 0): the compile's temporaries would stay born
	born_c := born && module_def_heat > 0
	if born_c {
		pborn_route(true)
	}
	mut built := module_def_closure_x(l.name, def, body_prog.body, l.mod, l.ds, module_def_heat > 0)
	// cx-core-code#378 P4: a lazy command's contract check and metadata, built
	// here as the eager build at [?lib] built them; a bundled text that fails
	// the check is a broken build
	if def.has_effects {
		if e := command_contract_check_local(&def) {
			panic('${e.code} ${e.message}')
		}
		built = Closure{
			...built
			cmd_meta: command_meta_of(&def, src_addr, code_addr)
		}
	}
	c := &Closure{
		...built
	}
	if born_c {
		pborn_route(false)
	}
	// The publish is a pointer store into the LazyDef, and the LazyDef was
	// built at `[?lib]`, before the interpreter's start-up epoch
	// (gc_epoch_once), so from the promotion cycle on it lives in the
	// collector's permanent generation (cx-home/v#15): a permanent object is
	// never traced again, and a pointer stored into it is found only through
	// the write barrier, which dirties its span so the next stop re-scans it.
	// Codegen emits that barrier around a V assignment, not around this
	// atomic store, so it is called here, before and after the store (the
	// protocol of assign.v's gen_cm_write_barrier). Without it the built
	// closure — body, native forward, compiled form — was reachable only from
	// an object the collector no longer reads, and was swept under a live def:
	// a def first called after a cycle read a freed body (CXER0001 `$do` is
	// not bound in flow.cx's f--check-do) or a freed compiled form (SIGBUS in
	// run_compiled_x), while every def built before the epoch was sound.
	start_trace_mark('def force', '${l.mod.name}:${l.name}', t_force)
	lazy_def_store_barrier(l)
	C.atomic_store_ptr(unsafe { voidptr(&l.forced) }, voidptr(c))
	lazy_def_store_barrier(l)
	// cx-core-code#368 P7 (C5): a forced def is code that never dies, built after the start-up
	// epoch. Noted to the collector, it joins the permanent generation at the load-quiet epoch
	// (the count still for 2 collections, cx-home/v vgc_quiet_epoch_tick) instead of being
	// traced again by every collection; under the epoch the small-heap lift is 75 %.
	// Only in the process's first top-level evaluation: a later one's defs may die with it
	// (g_top_evals, compiled_def.v; cx-core-code#387's retention test).
	// g_quiet_note (compiled_def.v, default true) switches the note; cx-core-code#407 had it off
	// while a stale pre-K1 V compiler's store gate was read as a collector defect.
	$if vgc ? {
		if g_quiet_note && g_top_evals < 2 {
			vgc_note_long_lived()
			build_epoch_note(gc_thread_allocated() - built0)
		}
	}
	return c
}

// https://github.com/cx-home/v/issues/134 C1: a bundled module's forced def body is code that
// never dies, so force() gives it to the collector's born-permanent spans (cx-home/v
// vgc_perm_route): an object allocated there is permanent and marked from birth, never traced by a
// later collection and never freed. Routing the whole force there kept the parse's and the build's
// temporaries for good too (pv134-p3a's probe: 5,750 KB born for 3,163 KB of bodies, peak +1.5
// MB) and the build's own stores into the born objects were re-read as dirt at every stop. So the
// body is built young as before and copied once: its program image (cx.emit_program_bin, which
// writes every field of every node) is decoded under the route, and the decode allocates the
// nodes, their lists and one copy of each distinct string, nothing it drops. A copy that does
// not read back to the same image is not used (the young body is; the copy's bytes stay born,
// counted in g_pborn_copy_miss). Only in the process's first top-level evaluation (as the
// load-quiet note: a later evaluation's defs may die with it, cx-core-code#387), only on the
// concurrent collector, and CX_PBORN_COPY=0 turns it off.
__global g_pborn_copy = i8(-1)
__global g_pborn_copies = u64(0)
__global g_pborn_copy_miss = u64(0)

// pborn_route turns the collector's born-permanent route on or off (cx-home/v vgc_perm_route)
fn pborn_route(on bool) {
	$if vgc_concurrent ? {
		vgc_perm_route(on)
	}
}

fn pborn_copy_on() bool {
	$if vgc_concurrent ? {
		if g_pborn_copy < 0 {
			g_pborn_copy = if os.getenv('CX_PBORN_COPY') == '0' { i8(0) } else { i8(1) }
		}
		return g_pborn_copy == 1 && g_quiet_note && g_top_evals < 2
	} $else {
		return false
	}
}

// born_kept_copy decodes a kept record's image IMG into born-permanent objects when its head names
// def NAME (https://github.com/cx-home/v/issues/134 C1): the record read back whole when it was kept
// (module_def_body_keep), so the copy is not written back; its strings stay views into the mapped
// file; none when the head is not NAME's or the image does not decode
fn born_kept_copy(img []u8, name string) ?cx.KeptDefBin {
	$if vgc_concurrent ? {
		hd := cx.def_kept_head_from_bin(img) or { return none }
		if hd.name != name {
			return none
		}
		vgc_perm_route(true)
		k := cx.def_kept_from_bin(img) or {
			vgc_perm_route(false)
			g_pborn_copy_miss++
			return none
		}
		vgc_perm_route(false)
		g_pborn_copies++
		return k
	}
	return none
}

// born_body_copy decodes IMG (a body's program image) into born-permanent objects; none when the
// image does not decode or the copy does not write the same image back
fn born_body_copy(img []u8) ?cx.Program {
	$if vgc_concurrent ? {
		if img.len == 0 {
			return none
		}
		vgc_perm_route(true)
		p := cx.parse_program_bin(img) or {
			vgc_perm_route(false)
			g_pborn_copy_miss++
			return none
		}
		vgc_perm_route(false)
		if cx.emit_program_bin(p) != img {
			g_pborn_copy_miss++
			return none
		}
		g_pborn_copies++
		return p
	}
	return none
}

// https://github.com/cx-home/cx-core-code/issues/454 step (a), the BUILD epoch. The load-quiet
// epoch above waits until the forcing stands still for 2 collections; a program in its first use
// of a large module (connector 61's graded row: 227 defs, 5.5 MB of bodies) never stands still,
// so every collection of that phase marked every body built so far again (collections 3 to 9 of
// the row drained 1 to 4.3 MB each; 0.40 G of the row's 1.25 G instructions). So every
// g_build_epoch_kb KB the forces allocate, force() takes a vgc_set_permanent epoch itself: the
// next stop promotes what was built until then and is still held, and a later collection traces
// the bodies no more. What it costs is vgc_set_permanent's: the program's own data live at that
// stop is kept to exit — in a first use, the module's own state. Bounded by g_build_epoch_max
// epochs a process, only in the process's first top-level evaluation (as the note), and
// CX_GC_BUILD_EPOCH_KB=<n> sets the step (0: off).
__global g_build_epoch_kb = i64(-1)
__global g_build_epoch_max = u32(16)
__global g_build_epochs = u32(0)
__global g_build_bytes = u64(0)

fn build_epoch_note(n u64) {
	if g_build_epoch_kb < 0 {
		v := os.getenv('CX_GC_BUILD_EPOCH_KB')
		g_build_epoch_kb = if v == '' { i64(1024) } else { v.i64() }
	}
	if g_build_epoch_kb <= 0 || g_build_epochs >= g_build_epoch_max {
		return
	}
	g_build_bytes += n
	if g_build_bytes < u64(g_build_epoch_kb) * 1024 {
		return
	}
	g_build_bytes = 0
	g_build_epochs++
	$if vgc ? {
		vgc_set_permanent()
	}
}

// lazy_def_store_barrier is the collector's write barrier for a pointer store
// into `l` (a no-op off the -gc e collector and outside its barrier regime).
@[inline]
fn lazy_def_store_barrier(l &LazyDef) {
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.forced) })
	}
}

// body is the closure's body: a lazy def's, built on the first read.
@[inline]
pub fn (c &Closure) body() []cx.ProgramNode {
	if isnil(c.lazy) {
		return c.body_
	}
	mut l := unsafe { c.lazy }
	if isnil(l.mod) {
		return if l.body_deferred() { l.force_body() } else { c.body_ }
	}
	return l.force().body_
}

// has_body reports whether the closure is a def with a body (not a builtin
// wrapper) without building a lazy program def's body (lever 6): the
// registration checks ask it of every sibling.
@[inline]
pub fn (c &Closure) has_body() bool {
	if !isnil(c.lazy) && isnil(c.lazy.mod) && c.lazy.body_deferred() {
		return true
	}
	return c.body().len > 0
}

// body_deferred reports whether a program def's body is built at its first
// read: parsed from its text (lever 6) or decoded from a built executable's
// body image (cx-core-code#179 piece 3).
@[inline]
fn (l &LazyDef) body_deferred() bool {
	return l.body_src.len > 0 || l.body_bin.len > 0
}

// force_body answers a lazy program def's body, parsing it on the first read
// from its text at its place — the parse eval_def made and checked where the
// def loaded, so it cannot fail here; once under lazy_def_mu and published
// with the same barrier-wrapped atomic store as force (lever 6).
fn (mut l LazyDef) force_body() []cx.ProgramNode {
	p := C.atomic_load_ptr(unsafe { voidptr(&l.body) })
	if p != unsafe { nil } {
		return unsafe { &LazyBody(p) }.body
	}
	mut mu := lazy_def_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	q := C.atomic_load_ptr(unsafe { voidptr(&l.body) })
	if q != unsafe { nil } {
		return unsafe { &LazyBody(q) }.body
	}
	if lazy_trace {
		eprintln('cx-lazy: body ${l.name}${if l.body_bin.len > 0 { ' (image)' } else { '' }}')
	}
	t_body := start_trace_t()
	// a built executable's def decodes its body image (cx-core-code#179
	// piece 3): the body the build parsed, at its place, field for field
	prog := if l.body_bin.len > 0 {
		cx.parse_program_bin(l.body_bin) or {
			panic('cx-core-code#179: [?def ${l.name}] body image does not decode: ${err.msg()}')
		}
	} else {
		code_parse_program_at(l.body_src, l.body_at) or {
			panic('cx-core-code#142: [?def ${l.name}] body parsed at its load and not at its first call: ${err.msg()}')
		}
	}
	start_trace_mark('def body', l.name, t_body)
	lb := &LazyBody{
		body: [prog.body]
	}
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.body) })
	}
	C.atomic_store_ptr(unsafe { voidptr(&l.body) }, voidptr(lb))
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.body) })
	}
	return lb.body
}

// fwd_native is the native a def forwards to ('' for none): a lazy def's,
// built on the first read.
@[inline]
pub fn (c &Closure) fwd_native() string {
	if isnil(c.lazy) || isnil(c.lazy.mod) {
		return c.fwd_native_
	}
	mut l := unsafe { c.lazy }
	return l.force().fwd_native_
}

// compiled is the def's compiled body (nil outside the subset): a lazy def's,
// built on the first read.
@[inline]
pub fn (c &Closure) compiled() &CompiledDef {
	if isnil(c.lazy) {
		return c.compiled_
	}
	mut l := unsafe { c.lazy }
	if isnil(l.mod) {
		return l.force_compiled(c)
	}
	f := l.force()
	if module_def_heat == 0 || !isnil(f.compiled_) {
		return f.compiled_
	}
	return l.heat_compiled(f, native_gen_live())
}

// heat_compiled answers a forced module def's compiled form once the def is hot
// (cx-core-code#368 C1): nil for its first module_def_heat - 1 reads (the
// caller runs the walker's body, as it does for a def outside the subset),
// then built once from the forced closure's parameters, specs and body, under
// lazy_def_mu, and published in `compiled` with force's barrier-wrapped store.
fn (mut l LazyDef) heat_compiled(f &Closure, now bool) &CompiledDef {
	p := C.atomic_load_ptr(unsafe { voidptr(&l.compiled) })
	if p != unsafe { nil } {
		return if p == voidptr(lazy_def_no_compile) { unsafe { nil } } else { unsafe { &CompiledDef(p) } }
	}
	// a unit generation reads the form now (now: native_gen_live), not as a call
	if !now && C.atomic_fetch_add_u64(voidptr(&l.calls), 1) + 1 < module_def_heat {
		return unsafe { nil }
	}
	mut mu := lazy_def_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	q := C.atomic_load_ptr(unsafe { voidptr(&l.compiled) })
	if q != unsafe { nil } {
		return if q == voidptr(lazy_def_no_compile) { unsafe { nil } } else { unsafe { &CompiledDef(q) } }
	}
	t_compile := start_trace_t()
	mut cd := &CompiledDef(unsafe { nil })
	if f.body_.len > 0 {
		if def := module_def_head_kept(l.mod, l.name) {
			cd = module_def_compile(def, f.params, f.param_specs, f.body_[0], l.mod, l.ds)
		}
	}
	// the def's walker runs before the line count as its compiled runs: the
	// native tier signs a def at native_hot_runs answered runs, so a form built
	// at call 64 with no runs signed at call 128 — later than at force, and a
	// short run's units were then still queued for the optimizing build at its
	// exit, so its warm run rebuilt them (native_nest_callee_first_test,
	// cli_umbrella_test's [par] warm run). Credited, the def signs on the
	// form's first answered run, as at force; a def called fewer times never
	// had a native unit either way.
	if !isnil(cd) {
		cd.runs = module_def_heat - 1
	}
	if lazy_trace {
		eprintln('cx-lazy: heat compile ${l.mod.name}:${l.name}')
	}
	start_trace_mark('def compile', '${l.mod.name}:${l.name}', t_compile)
	pub_cd := if isnil(cd) { lazy_def_no_compile } else { cd }
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.compiled) })
	}
	C.atomic_store_ptr(unsafe { voidptr(&l.compiled) }, voidptr(pub_cd))
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.compiled) })
	}
	return cd
}

// force_compiled answers a program def's compiled form (nil outside the
// compiled subset), compiling it on the first call — from the closure's own
// parameters, specs and body, over its defining scope, as eval_def compiled
// every def before (compile_def_if_pure). Built once under lazy_def_mu and
// published with the same barrier-wrapped atomic store as force: the LazyDef
// is made at the def, before the start-up epoch, so it is permanent by the
// time most defs are first called.
fn (mut l LazyDef) force_compiled(c &Closure) &CompiledDef {
	p := C.atomic_load_ptr(unsafe { voidptr(&l.compiled) })
	if p != unsafe { nil } {
		return if p == voidptr(lazy_def_no_compile) { unsafe { nil } } else { unsafe { &CompiledDef(p) } }
	}
	// the body is read before the lock: a lever-6 def builds its body under
	// the same lazy_def_mu (force_body), which is not reentrant
	body := c.body()
	mut mu := lazy_def_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	q := C.atomic_load_ptr(unsafe { voidptr(&l.compiled) })
	if q != unsafe { nil } {
		return if q == voidptr(lazy_def_no_compile) { unsafe { nil } } else { unsafe { &CompiledDef(q) } }
	}
	if lazy_trace {
		eprintln('cx-lazy: compile ${l.name}')
	}
	t_compile := start_trace_t()
	mut cd := &CompiledDef(unsafe { nil })
	// cx-private#2047: an impure program def compiles as compile_def_if_pure_specs
	// compiles one — call_e on, marked impure (a command with its declared
	// [effects]), so it runs native in OUT only and under its own narrowing;
	// memo and idempotent defs stay off, and where native code runs no impure def
	// (native_impure_compiles: neither a built executable nor a training run,
	// https://github.com/cx-home/cx-core-code/issues/371) an impure
	// def has no compiled tree, as before the seam
	impure := c.declared_impure || c.has_effects
	// under `cx run` a plain impure def (not a command) compiles for the
	// compiled tree (https://github.com/cx-home/cx-core-code/issues/413
	// DESIGN-413 step A: impure_tree_mark)
	tree_ok := !native_impure_compiles && !c.has_effects && !impure_tree_off
	if body.len > 0 && !(impure && (c.is_memo || c.is_idempotent || !(native_impure_compiles || tree_ok))) {
		cd = compile_def_x(c.params, c.param_specs, body[0], l.ds, impure, impure)
		if isnil(cd) && impure {
			cdx_why_note(l.name)
		}
		if !isnil(cd) {
			mark_self_tail(cd.root, l.name, false)
			mut cdm := unsafe { &CompiledDef(cd) }
			if impure {
				if native_impure_compiles {
					g_impure_compiles++
				}
				cdm.impure = true
				cdm.sname = l.name
				if c.has_effects {
					cdm.cmd = true
					cdm.ecaps = c.effects_caps()
				}
				if tree_ok {
					impure_tree_mark(mut cdm, body[0])
				}
			}
			if impure && tree_ok && !cdm.tree_eff {
				// a def the tree does not take keeps no compiled tree, as before
				cd = unsafe { nil }
				cdx_why_note(l.name)
			}
			if l.mod == unsafe { nil } {
				cdm.shash = l.shash
			}
		}
	}
	start_trace_mark('def compile', l.name, t_compile)
	pub_cd := if isnil(cd) { lazy_def_no_compile } else { cd }
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.compiled) })
	}
	C.atomic_store_ptr(unsafe { voidptr(&l.compiled) }, voidptr(pub_cd))
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.compiled) })
	}
	return cd
}
