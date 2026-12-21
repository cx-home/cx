@[has_globals]
module code

import os

// builtin_route.v — the builtin route (https://github.com/cx-home/cx-core-code/issues/371
// design-core371a C1, ADDENDUM B; the #383 / #384 half of the per-call cost).
//
// dispatch_call_fallback asked a builtin name of every stage in a fixed order —
// the core match, the ring-2 env entries, cx:eval-tree, the env-aware hooks (cx
// module, ft, log, test, validate, prof, io, sched, core-seq, similar, table) and
// then the env-free chain (stdlib_builtin) — and each stage answered `none` for
// a name not its own. A `str-` call walked the core match (78 string compares),
// both ring-2 env buckets, whose miss for a prefix no pack declares falls back to
// EVERY ring-2 env entry, eleven hooks, and the chain's family lookup, before
// strings answered it: 5,800 instructions a call above the loop on the optimized
// build, 78 % of a [$str-length] loop's samples under dispatch_call_fallback.
//
// The route is STATIC: for each name, the stages that MAY answer it, computed
// once from what each stage DECLARES (builtin_route_stages below) — never from
// which stage answered a call. A stage that answers a name only for some
// arguments (ft's index-with-opts answers only with a tokenizer closure and
// passes the plain form on) keeps its place, because the route is the ordered
// list of every stage whose declaration covers the name, asked in today's
// order. The env-free chain (stdlib_builtin) is the last stage and is in every
// route. A name no stage declares (no core name, no hook's name or prefix, no
// ring-2 env bucket, no code_slots family) takes the whole chain as before and is
// not kept. builtin_route_test.v holds every stage to its declaration: asked
// any builtin name its declaration does not cover, it answers none.

// the stages of dispatch_call_fallback, one bit each, in its order
const br_core = u32(1) << 0 // invoke_builtin_secret_aware
const br_ring2_env = u32(1) << 1 // ring2_stdlib_builtin_env_main
const br_eval_tree = u32(1) << 2 // cx:eval-tree
const br_cx_mod = u32(1) << 3 // the cx module's env arm
const br_ft = u32(1) << 4
const br_log = u32(1) << 5
const br_test = u32(1) << 6
const br_validate = u32(1) << 7
const br_prof = u32(1) << 8
const br_io = u32(1) << 9
const br_sched = u32(1) << 10
const br_core_seq = u32(1) << 11
const br_similar = u32(1) << 12
const br_table = u32(1) << 13
const br_stdlib = u32(1) << 14 // stdlib_builtin: in every route
const br_every = u32(0x7fff)

const br_stage_names = ['core', 'ring2-env', 'eval-tree', 'cx-module', 'ft', 'log', 'test',
	'validate', 'prof', 'io', 'sched', 'core-seq', 'similar', 'table', 'stdlib']

// BuiltinRoute — a name's stages, and the code_slots its family opens in the
// env-free chain (stdlib_name_slots: a name with neither is undeclared)
pub struct BuiltinRoute {
pub:
	stages u32
	slots  u64
	// cx-core-code#383 P2: slots was read for this name (a kept route; the
	// whole-chain default reads them in the chain), and its family is a
	// registered product family (register_stdlib_builtin clears every kept
	// route, so a later registration is read)
	known bool
	reg   bool
	// cx-core-code#415: the fewest arguments the name's native reads
	// (builtin_min_args, builtin_min_args.v); dispatch_call_fallback answers a
	// call with fewer the CXER0100 err instead of handing the native an
	// args[] it indexes past (a V panic ended the process). 0 = no floor.
	min_args int
	// cx-core-code#443: the index + 1 of the function a pack declared answers
	// this name alone (ring2_direct_register); 0 = none
	direct int
}

// builtin_route_core_names — every name invoke_builtin's match has an arm for
// (eval.v). builtin_route_test.v reads the match out of eval.v and holds this
// list equal to it, so an arm added there without a name here fails that test.
const builtin_route_core_names = ['caps', 'sqrt', 'cbrt', 'exp', 'log', 'log2', 'log10', 'pow',
	'count', 'length', 'empty', 'exists', 'kind-of', 'is-kind', 'is-err', 'frequencies', 'describe',
	'most-common', 'coalesce', 'fill', 'count-nonnull', 'present', 'first', 'last', 'identity',
	'upper', 'lower', 'eq', 'range', 'iterate', 'unfold', 'max', 'min', 'median', 'stddev',
	'percentile', 'union', 'union-all', 'year', 'month', 'day', 'dow', 'running-sum', 'sum', 'text',
	'validate-item', 'contains', 'starts-with', 'ends-with', 'substring', 'string-length',
	'normalize-space', 'concat', 'head', 'tail', 'reverse', 'distinct', 'nth', 'position', 'avg',
	'abs', 'floor', 'ceiling', 'round', 'odd', 'even', 'mod', 'div', 'idiv', 'not', 'and', 'or',
	'name', 'local-name', 'attr', 'attrs', 'string', 'cast']

// builtin_route_stages — the stages before the env-free chain whose
// declaration covers NAME. Each hook's declaration is the gate it opens with
// (the names or the prefix its match holds); the ring-2 env entries declare
// their prefixes at registration (ring2_env_register_main / _shared).
fn builtin_route_stages(name string) u32 {
	mut s := u32(0)
	if name in builtin_route_core_names {
		s |= br_core
	}
	if ring2_env_prefix_declared(ring2_name_prefix(name)) {
		s |= br_ring2_env
	}
	if name == 'cx:eval-tree' {
		s |= br_eval_tree
	}
	if name.starts_with('cx:') || name.starts_with('cx-') {
		s |= br_cx_mod
	}
	if name == 'ft-index-with-opts' {
		s |= br_ft
	}
	if name.starts_with('log-') {
		s |= br_log
	}
	if name.starts_with('test-') {
		s |= br_test
	}
	if name in ['register-schema', 'validate-against', 'enum-values', 'validate-shape'] {
		s |= br_validate
	}
	if name.starts_with('prof-') || name.starts_with('perf-') {
		s |= br_prof
	}
	if name.starts_with('io-') {
		s |= br_io
	}
	if name.starts_with('sched-') {
		s |= br_sched
	}
	if name == 'any' || name == 'every' {
		s |= br_core_seq
	}
	if name == 'sort' {
		s |= br_similar
	}
	if name.starts_with('table-') {
		s |= br_table
	}
	return s
}

// ring2_env_prefix_declared: a ring-2 env entry (main or shared) declared PFX
// — or some entry declared no prefix, and so may answer any name
fn ring2_env_prefix_declared(pfx string) bool {
	for ps in g_ring2_env_main_pfx {
		if ps.len == 0 || (pfx != '' && pfx in ps) {
			return true
		}
	}
	for ps in g_ring2_env_shared_pfx {
		if ps.len == 0 || (pfx != '' && pfx in ps) {
			return true
		}
	}
	// an entry registered with no recorded prefixes at all
	return g_ring2_env_main.len > g_ring2_env_main_pfx.len
		|| g_ring2_env_shared.len > g_ring2_env_shared_pfx.len
}

// ring2_free_prefix_declared: a ring-2 env-free pack declared NAME's prefix
// (ring2_builtin_register, sealed into g_ring2_by_prefix) — the env-free chain,
// which is in every route, asks that bucket in its first pass, so the name is
// declared though no stage before the chain and no code slot holds it
// (https://github.com/cx-home/cx-core-code/issues/413: cx-platform-identity's
// `session-` verbs took every stage, every ring-2 env dispatcher included, and
// computed their route again on every call — 13.3 K instructions a
// [$session-token-get])
fn ring2_free_prefix_declared(name string) bool {
	pfx := ring2_name_prefix(name)
	return pfx != '' && pfx in g_ring2_by_prefix
}

// builtin_route_compute is NAME's route, or none when no stage and no ring-2
// env-free pack declares it
fn builtin_route_compute(name string) ?BuiltinRoute {
	st := builtin_route_stages(name)
	sm := stdlib_name_slots(name)
	direct := g_ring2_direct_ix[name] or { 0 }
	if st == 0 && sm == 0 && direct == 0 && !ring2_free_prefix_declared(name) {
		return none
	}
	return BuiltinRoute{
		stages:   st | br_stdlib
		slots:    sm
		known:    true
		reg:      stdlib_name_family(name) in g_stdlib_builtin_by_family
		min_args: builtin_min_args(name)
		direct:   direct
	}
}

// ── the table: name -> route, built as names are first called ─────────────
// Read without a lock: the map is published whole by an atomic pointer and
// never written after (a new name makes a new map under the spin lock). Held
// to br_table_cap names; a name past it is routed without being kept. A
// ring-2 env registration clears it (ring_registry.v), so a declaration
// added later is read.
const br_table_cap = 4096

__global (
	g_br_table voidptr // &map[string]BuiltinRoute
	g_br_lock  u32
	// the generation of the route registrations (builtin_route_clear)
	g_br_gen   u64
	// test switches (builtin_route_test.v): count the dispatchers a call asks
	g_br_probe bool
	g_br_asked u64
	// cx-core-code#383 P2 (builtin_route_test.v test g): stdlib_name_slots
	// lookups and product-registry probes while g_br_probe is on
	g_br_name_slots u64
	g_br_reg_probes u64
	// cx-core-code#410: entries into stdlib_builtin_chain_every while
	// g_br_probe is on (arr_site_gate_test.v)
	g_br_every      u64
	// cx-core-code#443 S5 (call_route_test.v): builtin_route's lookups of the
	// one name g_br_probe_name while g_br_probe is on
	g_br_lookups    u64
	g_br_probe_name string
	// a test's switch: every call takes the whole chain (the route unread)
	g_br_off   bool
)

// br_off_env: CX_BUILTIN_ROUTE=0 sets g_br_off for a process (a test's switch:
// route_sweep_test reads every pack-prefixed name the platform calls with the
// route and without it, https://github.com/cx-home/cx-core-code/issues/413)
const br_off_env = os.getenv('CX_BUILTIN_ROUTE') == '0'

// builtin_route is NAME's route; `none` means the whole chain, as before
fn builtin_route(name string) ?BuiltinRoute {
	if g_br_probe && name == g_br_probe_name {
		g_br_lookups++
	}
	p := C.atomic_load_ptr(unsafe { voidptr(&g_br_table) })
	if p != unsafe { nil } {
		rp := unsafe { &BuiltinRoute((&map[string]BuiltinRoute(p)).value_ptr(name)) }
		if !isnil(rp) {
			return *rp
		}
	}
	r := builtin_route_compute(name)?
	builtin_route_keep(name, r)
	return r
}

fn builtin_route_keep(name string, r BuiltinRoute) {
	mut expected := u32(0)
	if !C.atomic_compare_exchange_strong_u32(unsafe { voidptr(&g_br_lock) }, voidptr(&expected), 1) {
		// another thread is publishing: route this call without keeping it
		return
	}
	p := C.atomic_load_ptr(unsafe { voidptr(&g_br_table) })
	mut next := map[string]BuiltinRoute{}
	if p != unsafe { nil } {
		cur := unsafe { &map[string]BuiltinRoute(p) }
		if cur.len >= br_table_cap {
			C.atomic_store_u32(unsafe { voidptr(&g_br_lock) }, 0)
			return
		}
		next = unsafe { (*cur).clone() }
	}
	next[name] = r
	m := &map[string]BuiltinRoute{}
	unsafe {
		*m = next
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_br_table) }, voidptr(m))
	C.atomic_store_u32(unsafe { voidptr(&g_br_lock) }, 0)
}

// builtin_route_clear drops every kept route (a ring-2 env registration), the
// ones call nodes keep too (CallRoute): the generation they are stamped with
// moves — after the table is dropped, so no site stamps a dropped route with the
// new generation
fn builtin_route_clear() {
	C.atomic_store_ptr(unsafe { voidptr(&g_br_table) }, unsafe { nil })
	C.atomic_fetch_add_u64(voidptr(&g_br_gen), 1)
}

// CallRoute is what a compiled call site of an impure native keeps of its name
// (CN.rhit): the route, and whether the native keeps no reference to its argument
// array (crun_args_unkept) — two table lookups a call before
// (https://github.com/cx-home/cx-core-code/issues/443). One immutable record
// published by one pointer store, as CCallHit is; a record of another generation
// is made again.
@[heap]
struct CallRoute {
	gen    u64
	route  BuiltinRoute
	unkept bool
	// direct: the pack's one function answers the name (ring2_direct_register)
	// and none of dispatch_call_fallback_at's stages before it is the name's
	direct bool
}

// cn_call_route answers N's record, made at the site's first call; nil while a
// test's switch has the routes off (every call then takes the whole chain)
fn cn_call_route(n &CN) &CallRoute {
	if g_br_off || br_off_env {
		return unsafe { nil }
	}
	// read before the route is: a registration between the two leaves the
	// record a generation behind, and the next call makes it again
	gen := C.atomic_load_u64(voidptr(&g_br_gen))
	h := unsafe { &CallRoute(C.atomic_load_ptr(voidptr(&n.rhit))) }
	if !isnil(h) && h.gen == gen {
		return h
	}
	route := builtin_route(n.name) or {
		// no stage declares it: every stage, as dispatch_call_fallback takes it
		BuiltinRoute{
			stages:   br_every
			min_args: builtin_min_args(n.name)
		}
	}
	rec := &CallRoute{
		gen:    gen
		route:  route
		unkept: crun_args_unkept(n.name)
		direct: route.direct > 0 && n.name != receive_call_name && n.name != 'env-stack'
			&& !n.name.starts_with('sql-') && !n.name.starts_with('map-')
			&& !arr_stage_name(n.name)
	}
	unsafe {
		mut m := &CN(n)
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.rhit))
		}
		C.atomic_store_ptr(voidptr(&m.rhit), voidptr(rec))
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.rhit))
		}
	}
	return rec
}

// br_ask: the route holds STAGE — and, when a test counts, one more asked
@[inline]
fn br_ask(stages u32, stage u32) bool {
	if stages & stage == 0 {
		return false
	}
	if g_br_probe {
		g_br_asked++
	}
	return true
}

// br_count adds one to the dispatchers-asked counter when a test has it on
@[inline]
fn br_count() {
	if g_br_probe {
		g_br_asked++
	}
}
