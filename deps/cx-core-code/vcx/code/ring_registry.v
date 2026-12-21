@[has_globals]
module code

import cx

// ring_registry.v — the Ring-1 side of the I3 Ring-1/2 dispatch seam
// (#651/#516, cx_partition.md §3; ledger census note N1).
//
// Before I3, stdlib_builtin (stdlib_dispatch.v) and stdlib_builtin_env
// (eval.v) were STATIC chains of direct calls — the evaluator held
// compile-time references to every Ring-2 pack (store, sql, net, http,
// bus, journal, fabric, session, authz, did, vc, xap, xsp, …), which
// inverts the §3 import contract (Ring 1 MUST NOT import Ring 2). This
// registry turns those references around: Ring-2 packs REGISTER their
// dispatch entries here at module-init time (ring2_register.v today;
// the Ring-2 module's own init() once the files move out), and the
// Ring-1 chains probe the registry at the positions the direct calls
// used to occupy.
//
// Ordering note (why one probe point per chain is enough): every
// registered entry is name-gated — it returns `none` unless the verb
// name belongs to its own pack, and pack name-sets are disjoint by
// construction (module-prefixed primitive names). Collapsing the
// interleaved chain positions into one probe point therefore changes
// no observable dispatch outcome; the registry preserves the ORIGINAL
// relative order of the ring-2 entries regardless, so even a future
// (accidental) overlap resolves exactly as the pre-split chain did.
//
// Two env lists exist because the pre-split chains had two
// compositions: the MAIN chain (stdlib_builtin_env) probed serve-file
// + store's env paths, the closure-callback chain
// (try_stdlib_builtin_env) did not. The split preserves that split —
// behavior-identical refactor, no reachability widening.

pub type Ring2Builtin = fn (name string, args []cx.Node) ?cx.Node

pub type Ring2BuiltinEnv = fn (name string, args []cx.Node, mut env MatchEnv) ?cx.Node

// Ring2AttrBuiltin answers a call written `[$verb ARGS]@attr` (one attribute
// step) with that attribute alone, when the verb's answer is an element whose
// attribute it can give without building the element
// (https://github.com/cx-home/cx-platform-reference/issues/15: the CSV -> sqlite
// load reads `[$sql-exec …]@changes` a row, and the [result changes= last-rowid=]
// it built for that read was a third of the row's bytes). `none` = not this
// pack's verb or attribute, and nothing was done: the call takes its own path.
// Otherwise the call has run, once: `is_attr` answers `attr` (the walker makes
// the scalar the attribute step would read off the element); else `node` is the
// verb's whole answer (an err, another engine's element), which the step then
// reads as always.
pub type Ring2AttrBuiltin = fn (name string, args []cx.Node, attr string) ?Ring2AttrAnswer

pub struct Ring2AttrAnswer {
pub:
	is_attr bool
	attr    cx.Attribute
	node    cx.Node
}

// Ring2Directive — a [?directive] handler (the services family: the
// eval_directive match probes the map for names it does not own).
pub type Ring2Directive = fn (d cx.ProgramDirective, mut env MatchEnv) !cx.Node

// Ring2WaitForService — the [?wait-for :service] arm.
pub type Ring2WaitForService = fn (handle_node cx.ProgramNode, mut env MatchEnv) !cx.Node

// Ring2ClientCall — the [http-client] postfix-call dispatcher probed by
// dispatch_call_fallback when the first argument is an [http-client].
pub type Ring2ClientCall = fn (name string, target_val cx.Node, args []cx.Node, mut env MatchEnv) ?cx.Node

// Ring2PkgSource — the pkg: module-source resolver (distribution
// engine); the module loader probes it for .pkg_url references.
pub type Ring2PkgSource = fn (ref string) !string

// Ring2EnvReset — a per-program server-held-state reset run by new_env.
pub type Ring2EnvReset = fn ()

// Ring2IterWalk / Ring2IterWalkStreamed — live-source iterator walkers
// ([?for] over net accept / http accept / SSE frames / net lines /
// chunks), keyed by cx.IteratorSourceKind. The Ring-1 kinds
// (.iter_iterate / .iter_unfold) never enter the registry.
pub type Ring2IterWalk = fn (source_val cx.IteratorNode, c cx.ProgramForClause, clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv, mut out []cx.Node, mut limit_state ForLimitState) !

pub type Ring2IterWalkStreamed = fn (source_val cx.IteratorNode, c cx.ProgramForClause, clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv, mut ctx StreamCtx, mut limit_state ForLimitState) !

// Ring2SubOps — the delivery.md §4 consumption seam: a Ring-2 subscription
// kind claims the core consumption verbs for its handle element (keyed by
// element name, e.g. 'live-sub'), so `[?receive]` and `[?select]`'s
// receive-readiness accept the handle exactly as they accept a channel.
// `[?close]` needs no arm here: a registered subscription handle carries the
// `__cx_close_id__` close-contract stamp (SAP §5.1), and [?close] fires it.
// First consumer: cx-platform/live's observe handle (stream 3, #675); #762
// generalizes the same arms across every §4 instance.
//   receive: max=0 → the unbatched form (one delivery); max>0 → the U1.12a
//   batch form (returns the sequence received, up to max, waiting up to
//   deadline_ms; deadline_ms=-1 → no deadline).
//   ready: answers "is a delivery available without blocking" (the §4
//   readiness clause) — MUST NOT consume.
pub struct Ring2SubOps {
pub:
	receive fn (sub cx.Node, max int, deadline_ms i64, mut env MatchEnv) cx.Node = unsafe { nil }
	ready   fn (sub cx.Node, mut env MatchEnv) bool = unsafe { nil }
}

__global (
	g_ring2_impure_names     map[string]bool
	// g_ring2_args_unkept — the Ring-2 natives a pack declared keep no
	// reference to their argument array (ring2_args_unkept_register)
	g_ring2_args_unkept map[string]bool
	// g_ring2_direct_ix / g_ring2_direct_fns — the Ring-2 natives a pack declared
	// one function of its answers alone (ring2_direct_register): name -> index + 1
	g_ring2_direct_ix  map[string]int
	g_ring2_direct_fns []Ring2Builtin
	// g_ring2_first — the Ring-2 natives a pack declared answer `null` only when
	// they did nothing and wrote nothing (ring2_first_register)
	g_ring2_first map[string]bool
	// g_nfirst_hits — the calls of a native-first def its native answered
	// (native_first_call), counted only under g_nfirst_probe (a test sets it:
	// off, no [par] thread writes the shared counters)
	g_nfirst_probe bool
	g_nfirst_hits  u64
	// g_nfirst_site — the same by the call site that asked: 0 the walker's call
	// (eval_call), 1 invoke_closure_lx (every other def call), 2 an effectful
	// compiled run's def call (exec_call_d_eff, before the def's entry)
	g_nfirst_site [3]u64
	// g_nfirst_heap_args — the native-first calls whose argument list (the
	// arguments, the default, the constants) was built on the heap, counted only
	// under g_nfirst_probe (https://github.com/cx-home/cx-core-code/issues/474 S4c)
	g_nfirst_heap_args u64
	g_ring2_builtins         []Ring2Builtin
	// g_ring2_attr / g_ring2_attr_pfx — the one-attribute answers
	// (Ring2AttrBuiltin) and the name prefix each claims (`sql-`)
	g_ring2_attr             []Ring2AttrBuiltin
	g_ring2_attr_pfx         []string
	// #1248 — the PREFIX INDEX over the three probe chains. A Ring-2
	// builtin name is `<pack>-<verb>` by convention, so the segment before
	// the first `-` selects the only packs that can claim it. Each bucket is
	// the ordered subsequence of its chain consisting of the packs that
	// DECLARED that prefix plus every pack that declared none, so probing a
	// bucket preserves registration order exactly (first claimer wins).
	//
	// The buckets are an ACCELERATOR, never the authority: a bucket miss
	// falls back to the full chain, so a prefix declaration that is wrong or
	// incomplete costs one extra bucket walk and can never change an answer.
	// Sealed once, after registration (ring2_registry_seal), and read-only
	// thereafter — no synchronization reaches a worker.
	g_ring2_prefixes         [][]string
	g_ring2_by_prefix        map[string][]Ring2Builtin
	g_ring2_env_shared_pfx   [][]string
	g_ring2_env_main_pfx     [][]string
	g_ring2_env_shared_by_prefix map[string][]Ring2BuiltinEnv
	g_ring2_env_main_by_prefix   map[string][]Ring2BuiltinEnv
	g_ring2_env_shared       []Ring2BuiltinEnv
	g_ring2_env_main         []Ring2BuiltinEnv
	g_ring2_directives       map[string]Ring2Directive
	g_ring2_wait_for_service []Ring2WaitForService
	g_ring2_client_call      []Ring2ClientCall
	g_ring2_pkg_source       []Ring2PkgSource
	g_ring2_env_resets       []Ring2EnvReset
	g_ring2_iter_walks          map[int]Ring2IterWalk
	g_ring2_iter_walks_streamed map[int]Ring2IterWalkStreamed
	g_ring2_sub_ops             map[string]Ring2SubOps
	// the pack each registration came from (cx-private#2008): see
	// ring2_pack_begin below
	g_ring2_pack_now        string
	g_ring2_packs           []string
	g_ring2_pack_families   map[string][]string
	g_ring2_pack_directives map[string][]string
	g_ring2_pack_pkg_source string
	g_ring2_pack_lines      []Ring2PackLine
)

// Ring2PackLine — one line of the composer: the exported C symbol that
// registers it and the pack it belongs to (ring2_pack_line).
pub struct Ring2PackLine {
pub:
	symbol string
	pack   string
}

// ring_registry_init empties every registry container. Called FIRST from the
// module init(), before any registration. The generated _vinit has already made
// each __global map and array live, so it clears in place and allocates nothing
// (making them again here was 3,964 bytes of every start-up: cx-private#2068).
fn ring_registry_init() {
	g_ring2_builtins.clear()
	g_ring2_attr.clear()
	g_ring2_attr_pfx.clear()
	g_ring2_prefixes.clear()
	g_ring2_by_prefix.clear()
	g_ring2_env_shared_pfx.clear()
	g_ring2_env_main_pfx.clear()
	g_ring2_env_shared_by_prefix.clear()
	g_ring2_env_main_by_prefix.clear()
	g_ring2_env_shared.clear()
	g_ring2_env_main.clear()
	g_ring2_directives.clear()
	g_ring2_wait_for_service.clear()
	g_ring2_client_call.clear()
	g_ring2_pkg_source.clear()
	g_ring2_env_resets.clear()
	g_ring2_iter_walks.clear()
	g_ring2_iter_walks_streamed.clear()
	g_ring2_sub_ops.clear()
	g_ring2_pack_now = ''
	g_ring2_packs.clear()
	g_ring2_pack_families.clear()
	g_ring2_pack_directives.clear()
	g_ring2_pack_pkg_source = ''
	g_ring2_pack_lines.clear()
}

// ── Packs (cx-private#2008 slice 2) ──────────────────────────────────────
// An executable holds only its program's import closure, so a product whose
// natives the closure never calls is not linked into it. The composer (xap's
// ring2_register_all) names each pack before it registers, and every
// registration below records what that pack declared: the families of its
// natives (the prefixes it registers, and the families register_stdlib_builtin
// takes), its directives, and the pkg: resolver. `cx build` reads them back on
// the full cx (ring2_packs_needed) to choose the packs OUT links. A
// registration made before any ring2_pack_begin (code's own Ring-1 entries,
// ring1_register.v) belongs to no pack and is in every executable.

// ring2_pack_begin names the pack whose registrations follow.
pub fn ring2_pack_begin(name string) {
	g_ring2_pack_now = name
	if name != '' && name !in g_ring2_packs {
		g_ring2_packs << name
	}
}

// ring2_pack_line names the pack of one composer line and the exported C
// symbol that runs it, so `cx build` can write a fill that calls the lines of
// the packs its program needs, in the composer's order.
pub fn ring2_pack_line(pack string, symbol string) {
	ring2_pack_begin(pack)
	g_ring2_pack_lines << Ring2PackLine{symbol, pack}
}

// ring2_pack_lines answers the composer's lines in registration order.
pub fn ring2_pack_lines() []Ring2PackLine {
	return g_ring2_pack_lines.clone()
}

// ring2_pack_end: the registrations that follow belong to no pack.
pub fn ring2_pack_end() {
	g_ring2_pack_now = ''
}

fn ring2_pack_note_families(families []string) {
	if g_ring2_pack_now == '' {
		return
	}
	mut have := g_ring2_pack_families[g_ring2_pack_now] or { []string{} }
	for f in families {
		if f !in have {
			have << f
		}
	}
	g_ring2_pack_families[g_ring2_pack_now] = have
}

// ring2_packs_needed answers, in registration order, the packs a program
// needs: those with a family among `families` (the natives its closure
// calls), a directive among `directives` (the directives it writes), or the
// pkg: resolver when it imports a pkg: module.
pub fn ring2_packs_needed(families map[string]bool, directives map[string]bool, pkg bool) []string {
	mut out := []string{}
	for p in g_ring2_packs {
		mut need := pkg && p == g_ring2_pack_pkg_source
		for f in g_ring2_pack_families[p] or { []string{} } {
			if f in families {
				need = true
			}
		}
		for d in g_ring2_pack_directives[p] or { []string{} } {
			if d in directives {
				need = true
			}
		}
		if need {
			out << p
		}
	}
	return out
}

// ring2_pack_names answers every pack registered, in registration order.
pub fn ring2_pack_names() []string {
	return g_ring2_packs.clone()
}

// ring2_builtin_register appends an env-free pack dispatcher
// (`<mod>_stdlib_builtin` shape) to the chain stdlib_builtin probes.
// `prefixes` — the `<pack>` segments this dispatcher claims (#1248). Pass
// none and the pack is probed for EVERY name, as it was before the index;
// pass the wrong one and the chain fallback still resolves it.
pub fn ring2_builtin_register(f Ring2Builtin, prefixes ...string) {
	g_ring2_builtins << f
	g_ring2_prefixes << prefixes.clone()
	ring2_pack_note_families(prefixes)
}

// ring2_attr_builtin_register adds a one-attribute answer (Ring2AttrBuiltin)
// for the verbs whose names start with `prefix` (with its `-`: 'sql-').
pub fn ring2_attr_builtin_register(f Ring2AttrBuiltin, prefix string) {
	g_ring2_attr << f
	g_ring2_attr_pfx << prefix
}

// ring2_name_prefix is the index key: the segment before the first `-`
// (`store-open` → `store`). A name with no `-` has no pack segment and goes
// straight to the chain. The answer is a VIEW of `name` (no copy): every
// caller only looks it up in a prefix bucket map and drops it — a slice copied
// it, one allocation on every builtin call that reaches the ring-2 chains
// (cx-private#1869).
@[inline]
fn ring2_name_prefix(name string) string {
	i := name.index_u8(`-`)
	if i <= 0 {
		return ''
	}
	return unsafe { name.substr_unsafe(0, i) }
}

// ring2_registry_seal builds the prefix buckets from the registered chains.
// Called ONCE at the end of registration; the registry is write-once at init
// (documented on ring_registry_init), so a later register would not be seen —
// which is why a bucket miss falls back to the full chain rather than
// answering "no pack".
pub fn ring2_registry_seal() {
	// a declaration added: every kept builtin route is read again (cx-core-code#371)
	builtin_route_clear()
	g_ring2_by_prefix = ring2_seal_bucket(g_ring2_builtins, g_ring2_prefixes)
	g_ring2_env_shared_by_prefix = ring2_seal_bucket(g_ring2_env_shared, g_ring2_env_shared_pfx)
	g_ring2_env_main_by_prefix = ring2_seal_bucket(g_ring2_env_main, g_ring2_env_main_pfx)
}

// ring2_seal_bucket is the one bucket-building rule, shared by the three
// chains: every declared prefix gets a bucket, and a pack that declared no
// prefix joins EVERY bucket at its registration position (it claims names the
// index cannot predict, so it must keep its place in the order).
fn ring2_seal_bucket[T](chain []T, pfx [][]string) map[string][]T {
	mut names := []string{}
	for ps in pfx {
		for pname in ps {
			if pname != '' && pname !in names {
				names << pname
			}
		}
	}
	mut out := map[string][]T{}
	for pname in names {
		mut bucket := []T{}
		for i, f in chain {
			declared := if i < pfx.len { pfx[i] } else { []string{} }
			if declared.len == 0 || pname in declared {
				bucket << f
			}
		}
		out[pname] = bucket
	}
	return out
}

// ring2_env_register_shared appends an env-aware pack dispatcher probed
// by BOTH stdlib_builtin_env and try_stdlib_builtin_env (the pre-split
// membership of http/bus/journal/fabric/xap).
pub fn ring2_env_register_shared(f Ring2BuiltinEnv, prefixes ...string) {
	// a declaration added: every kept builtin route is read again (cx-core-code#371)
	builtin_route_clear()
	g_ring2_env_shared << f
	g_ring2_env_shared_pfx << prefixes.clone()
	ring2_pack_note_families(prefixes)
}

// ring2_env_register_main appends an env-aware pack dispatcher probed
// ONLY by the main stdlib_builtin_env chain (pre-split membership:
// serve-file, store's modify-doc closure path).
pub fn ring2_env_register_main(f Ring2BuiltinEnv, prefixes ...string) {
	// a declaration added: every kept builtin route is read again (cx-core-code#371)
	builtin_route_clear()
	g_ring2_env_main << f
	g_ring2_env_main_pfx << prefixes.clone()
	ring2_pack_note_families(prefixes)
}

// ring2_stdlib_builtin probes the registered env-free chain.
fn ring2_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if bucket := g_ring2_by_prefix[ring2_name_prefix(name)] {
		for f in bucket {
			if r := f(name, args) {
				return r
			}
		}
		// A bucket miss is NOT an answer — a prefix the index does not know
		// about, or a pack whose declaration is incomplete, still resolves.
		// Only the packs the bucket already probed are re-probed, so this
		// costs at most the pre-#1248 walk.
		if bucket.len == g_ring2_builtins.len {
			return none
		}
	}
	for f in g_ring2_builtins {
		if r := f(name, args) {
			return r
		}
	}
	return none
}

// ring2_stdlib_builtin_env_main probes main-only entries, then shared.
fn ring2_stdlib_builtin_env_main(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	pfx := ring2_name_prefix(name)
	// cx-core-code#383: a bucket the index does not hold is read as length 0
	// without building an empty array for it — under vgc `[]T{}` allocates
	// (the conservative-retention contract), and this probe runs on every
	// builtin call the chain does not answer first: two allocations a call
	// (73 of 4,557 samples of a pure-cx validation pass)
	// The buckets are read through value_ptr: `if b := m[k]` heap-allocates
	// its miss (24 B a read on the V fork), 48 B a call for a name neither
	// bucket holds (builtin_dispatch_gate_test.v row a, box-2 09:32 12-08).
	mut main_n := 0
	mut shared_n := 0
	main_p := unsafe { &[]Ring2BuiltinEnv(g_ring2_env_main_by_prefix.value_ptr(pfx)) }
	if !isnil(main_p) {
		main_n = main_p.len
		for f in *main_p {
			if r := f(name, args, mut env) {
				return r
			}
		}
	}
	shared_p := unsafe { &[]Ring2BuiltinEnv(g_ring2_env_shared_by_prefix.value_ptr(pfx)) }
	if !isnil(shared_p) {
		shared_n = shared_p.len
		for f in *shared_p {
			if r := f(name, args, mut env) {
				return r
			}
		}
	}
	if (main_n > 0 || shared_n > 0) && main_n == g_ring2_env_main.len
		&& shared_n == g_ring2_env_shared.len {
		return none
	}
	for f in g_ring2_env_main {
		if r := f(name, args, mut env) {
			return r
		}
	}
	for f in g_ring2_env_shared {
		if r := f(name, args, mut env) {
			return r
		}
	}
	return none
}

// ring2_stdlib_builtin_env_shared probes shared entries only (the
// closure-callback chain's pre-split membership).
fn ring2_stdlib_builtin_env_shared(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if bucket := g_ring2_env_shared_by_prefix[ring2_name_prefix(name)] {
		for f in bucket {
			if r := f(name, args, mut env) {
				return r
			}
		}
		if bucket.len == g_ring2_env_shared.len {
			return none
		}
	}
	for f in g_ring2_env_shared {
		if r := f(name, args, mut env) {
			return r
		}
	}
	return none
}

// ── directive / slot hooks ───────────────────────────────────────────

// ring2_directive_register claims a [?name] the pure-functional
// evaluator subset does not own.
pub fn ring2_directive_register(name string, f Ring2Directive) {
	g_ring2_directives[name] = f
	if g_ring2_pack_now != '' {
		mut have := g_ring2_pack_directives[g_ring2_pack_now] or { []string{} }
		have << name
		g_ring2_pack_directives[g_ring2_pack_now] = have
	}
}

pub fn ring2_wait_for_service_register(f Ring2WaitForService) {
	g_ring2_wait_for_service << f
}

pub fn ring2_client_call_register(f Ring2ClientCall) {
	g_ring2_client_call << f
}

pub fn ring2_pkg_source_register(f Ring2PkgSource) {
	g_ring2_pkg_source << f
	g_ring2_pack_pkg_source = g_ring2_pack_now
}

// ring2_env_reset_register adds a per-program state reset run by
// new_env (the pre-split direct calls: session, authz).
pub fn ring2_env_reset_register(f Ring2EnvReset) {
	g_ring2_env_resets << f
}

// ring2_run_env_resets — new_env's probe.
fn ring2_run_env_resets() {
	for f in g_ring2_env_resets {
		f()
	}
}

// ring2_iter_walk_register claims a live-source iterator kind (both
// variants registered together — every Ring-2 source has both).
pub fn ring2_iter_walk_register(kind cx.IteratorSourceKind, w Ring2IterWalk, ws Ring2IterWalkStreamed) {
	g_ring2_iter_walks[int(kind)] = w
	g_ring2_iter_walks_streamed[int(kind)] = ws
}

// ring2_sub_ops_register claims a subscription handle element name for the
// delivery.md §4 consumption verbs.
pub fn ring2_sub_ops_register(kind string, ops Ring2SubOps) {
	g_ring2_sub_ops[kind] = ops
}

// ring2_sub_ops_for probes the registry by the value's element name —
// [?receive]/[?select]/[?close]'s subscription arm.
fn ring2_sub_ops_for(n cx.Node) ?Ring2SubOps {
	if n.is_element() {
		n_el := n.element()
		if ops := g_ring2_sub_ops[n_el.name] {
			return ops
		}
	}
	return none
}

// ring2_impure_register feeds Ring-2 pack verb names into the Ring-1
// purity classification (stream 10, the anti-2PC guard's discovery: an
// UNCLASSIFIED callee defaults to pure, so a fold fn reaching a Ring-2
// verb — [$journal:read] inside a reducer, the 2PC-shaped coordinator
// read — slipped the CXER4611 guard and deadlocked on the pack's own
// mutex instead of refusing loud). The same seam pattern as the dispatch
// registration: Ring 2 declares, Ring 1 consults, no ring names cross.
pub fn ring2_impure_register(names []string) {
	for n in names {
		g_ring2_impure_names[n] = true
	}
}

// ring2_args_unkept_register: a pack's natives whose call keeps no reference
// to its argument array — each reads its arguments during the call (a value it
// keeps is the argument's node, copied) and answers from arrays of its own — so
// a compiled effectful run hands them arguments in the run's own slots (abuf),
// as it does the db pack's statements, and the call allocates no argument array
// (https://github.com/cx-home/cx-core-code/issues/443).
pub fn ring2_args_unkept_register(names []string) {
	for n in names {
		g_ring2_args_unkept[n] = true
	}
	// a call site that kept the name as undeclared asks again (CallRoute)
	builtin_route_clear()
}

// ring2_direct_register: natives that `f`, a function the pack also registers in
// the chain, answers alone — no core builtin, env hook or earlier dispatcher
// answers them. A call of one is handed to `f` once its route's argument floor is
// read (dispatch_call_fallback), with the arity refusal and the operand-fault
// reset stdlib_builtin_r applies, instead of walking the stages and the chain to
// it; `f` answering none walks the chain as before
// (https://github.com/cx-home/cx-core-code/issues/443).
pub fn ring2_direct_register(names []string, f Ring2Builtin) {
	g_ring2_direct_fns << f
	for n in names {
		g_ring2_direct_ix[n] = g_ring2_direct_fns.len
	}
	// a kept route of a newly declared name is read again
	builtin_route_clear()
}

// ring2_first_register: natives a pack also declared through
// ring2_direct_register whose answer `null` means the native did nothing and
// wrote nothing, for any arguments. A bundled module def whose body asks such a
// native first — `[?let [= $q [$NATIVE p1 … pk C…]] [?if [= $q null] [then BODY]
// [else $q]]]` over its own parameters and the module's [?const]s — is answered
// by the native directly, and only a `null` runs the def's own path, which asks
// the native again (module_def_native_first, native_first_call;
// https://github.com/cx-home/cx-core-code/issues/474).
pub fn ring2_first_register(names []string) {
	for n in names {
		g_ring2_first[n] = true
	}
}

// ring2_direct_call answers a call of a declared native through its function
// (ring2_direct_register); none when the name was not declared or the function
// answered none
@[inline]
fn ring2_direct_call(ix int, name string, args []cx.Node) ?cx.Node {
	if ix <= 0 || ix > g_ring2_direct_fns.len {
		return none
	}
	clear_operand_fault()
	if e := effect_point_arity_refusal(name, args) {
		return e
	}
	f := g_ring2_direct_fns[ix - 1]
	if r := f(name, args) {
		return r
	}
	return none
}

pub fn ring2_is_impure(name string) bool {
	return g_ring2_impure_names[name] or { false }
}

// ring2_impure_names returns every Ring-2 verb the packs have declared
// impure, sorted. Exposed for the DGX-1 effect graph
// (ledger/rulings_2026_08_21_diagram_capabilities.md): a Ring-2 verb's
// CAPABILITY charge is made inside the pack and is not in the static
// §2.1 effect-point table, so the graph must render it as an explicit
// opacity source rather than classify it — which it can only do if it
// can tell a Ring-2 verb apart from an ordinary pure name.
pub fn ring2_impure_names() []string {
	mut out := []string{}
	for n, _ in g_ring2_impure_names {
		out << n
	}
	out.sort()
	return out
}
