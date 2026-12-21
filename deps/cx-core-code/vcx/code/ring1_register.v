module code

// ring1_register.v — the Ring-1 packs that reach the evaluator through the
// registry rather than through a static chain slot (RULED: RS-5, #1591
// item 7; ledger/rulings_2026_09_21_repo_split_1589.md).
//
// bus, the xsp FRAME codec and io's watch handle came down from
// vcx/platform by the membership test (cx_partition.md §10): each imports
// nothing above Ring 1, so each now compiles into every artifact that
// carries the code module — the cli and embed profiles included — instead
// of arriving only with the platform module's init(). Their env-free
// dispatch could take a slot in stdlib_dispatch.v's chain the way ws's
// does, but three of their entries have NO static Ring-1 slot at all: the
// env-aware arms (the stdlib_builtin_env / try_stdlib_builtin_env chains
// in eval.v probe the registry and nothing else for a pack), the
// [?receive]/[?select] subscription ops the watch handle needs, and the
// purity table a pure-required context consults. The registry is the one
// place those three chains look, so the packs register here, from the code
// module's own init() (stdlib_codec.v, right after ring_registry_init),
// exactly as the platform packs register from theirs (ring2_register.v).
//
// The registry keeps its `ring2_` names: the mechanism is the SEAM between
// the evaluator and any pack that fills it, not a statement about the ring
// of what fills it, and renaming it is a separate change. What this file
// changes observably is nothing: code's init() runs before platform's (V
// runs an imported module's init first), pack name-sets are disjoint by
// construction (`<pack>-<verb>`), and every entry below returns `none` for
// a name it does not own — so the probe order the pre-split chains had is
// preserved for every name that exists.
fn ring1_register_all() {
	// Purity (stream 10, #788; the parity gate in eval_semantics_umbrella_test.v
	// asserts every impure-declared [?def] reaches a callee classified impure):
	// the impure verbs of bus, from each wrapping [?def]'s declared purity in
	// stdlib/bus.cx, and io's watch-close — the WATCH handle is the one part
	// of the io pack that classifies here rather than through
	// capability_gated_prims (it carries its own read gate; io-watch and
	// io-watch-next are in the §2.1 mirror by name, effect_alignment.v).
	ring2_impure_register([
		'bus-close', 'bus-emit', 'bus-off', 'bus-on',
		'io-watch-close',
		// did's `resolve` is declared impure in stdlib/did.cx and stays so
		// (RULED: RS-14): the verb's CONTRACT is "resolve a DID", and the
		// method that needed the network left for cx-platform/did-web rather
		// than the declaration changing under a shipped surface.
		'did-resolve',
		// authz's DECISION half keeps two impure declarations of its own
		// (stdlib/authz.cx): resolve-cap reads the live basis and
		// verify-tier verifies a signature against it (RULED: RS-13).
		'authz-resolve-cap', 'authz-verify-tier',
	])
	$if cx_kit ? {
		C.cx_ring1_fill()
	} $else {
		ring1_fill_every()
	}
}

// ── the Ring-1 packs behind a fill in the link kit (cx-private#2008 slice 3) ──
//
// An executable `cx build` makes holds only its program's import closure. In
// the kit (-d cx_kit) ring1_register_all calls cx_ring1_fill, whose weak
// default below registers every pack, so the kit's own cx answers every
// name; the fill `cx build` writes for OUT is strong over it and calls only
// the installers of the packs whose family the closure names
// (ring1_symbols_needed), so `-dead_strip` drops the others. The registration
// order is the one the chains always had: each pack's names are its own
// `<family>-` names, so no two packs answer one name. code.md §9.2: in OUT a
// pack that is not linked answers nothing, and a name of its family refuses
// CXER0136, as a name of an unlinked slot or product does.

struct Ring1Pack {
	name     string
	families []string
}

const ring1_packs = [
	Ring1Pack{'bus', ['bus']},
	Ring1Pack{'xsp', ['xsp']},
	Ring1Pack{'did', ['did']},
	Ring1Pack{'vc', ['vc']},
	Ring1Pack{'authz', ['authz']},
	Ring1Pack{'iowatch', ['io']},
	Ring1Pack{'cxmod', ['cx']},
	Ring1Pack{'table', ['table']},
]

// ring1_symbols_needed answers, in registration order, the installers of the
// Ring-1 packs a program needs: those with a family among `families`.
pub fn ring1_symbols_needed(families map[string]bool) []string {
	return ring1_packs_needed(families).map('cx_ring1_' + it)
}

// ring1_packs_needed answers the names of those packs (OUT's record names them).
pub fn ring1_packs_needed(families map[string]bool) []string {
	mut out := []string{}
	for p in ring1_packs {
		if p.families.any(it in families) {
			out << p.name
		}
	}
	return out
}

fn C.cx_ring1_fill()

// ring1_fill_every is the kit's own fill: every pack, as the CLI has. OUT's
// fill, which `cx build` writes, is strong over it.
@[export: 'cx_ring1_fill']
@[weak]
fn ring1_fill_every() {
	ring1_bus()
	ring1_xsp()
	ring1_did()
	ring1_vc()
	ring1_authz()
	ring1_iowatch()
	ring1_cxmod()
	ring1_table()
}

// bus — env-free and env-aware halves under one family
@[export: 'cx_ring1_bus']
fn ring1_bus() {
	ring2_builtin_register(bus_stdlib_builtin, 'bus')
	ring2_env_register_shared(bus_stdlib_builtin_env, 'bus')
}

// the xsp FRAME codec — the declared Ring-1 half of cx-stdlib/xsp
// (registry/modules.cxd, `half=`): encode / decode / decode-all. The
// handshake natives (xsp-auth-*, cx-platform-xsp's vcx/xsp/ since D65d)
// register from the composer under the same `xsp` prefix; the two dispatchers
// claim disjoint names, so the bucket order between them is immaterial.
@[export: 'cx_ring1_xsp']
fn ring1_xsp() {
	ring2_builtin_register(xsp_stdlib_builtin, 'xsp')
}

// did and vc — RS-14's membership moves. Both are offline value arithmetic
// once the verbs that reach a network or a journal have left
// (cx-platform/did-web, cx-platform/vc-revocation), and those two register in
// platform under the SAME `did` / `vc` prefixes with disjoint names
// (`did-web-resolve`, `vc-revocation-*`), so bucket order is immaterial.
@[export: 'cx_ring1_did']
fn ring1_did() {
	ring2_builtin_register(did_stdlib_builtin, 'did')
}

@[export: 'cx_ring1_vc']
fn ring1_vc() {
	ring2_builtin_register(vc_stdlib_builtin, 'vc')
}

// authz's decision half. The journaled trust store registers in platform
// under the SAME `authz` prefix with disjoint names (RULED: RS-13), and the
// per-program env reset that clears the store registry is this half's while
// the durable-tier side table is cleared by the other's.
@[export: 'cx_ring1_authz']
fn ring1_authz() {
	ring2_builtin_register(authz_stdlib_builtin, 'authz')
	ring2_env_reset_register(authz_reset_state)
}

// io's watch handle: its env-aware arm, the [?receive]/[?select] ops and its
// env-free natives (a pack compiled out installs nothing)
@[export: 'cx_ring1_iowatch']
fn ring1_iowatch() {
	$if !cx_no_pack_io ? {
		ring2_env_register_shared(iowatch_stdlib_builtin_env, 'io')
		ring2_sub_ops_register('watch', Ring2SubOps{
			receive: iowatch_sub_receive
			ready:   iowatch_sub_ready
		})
		ring2_builtin_register(iowatch_stdlib_builtin, 'io')
	}
}

// the cx module (spec/03-approved/stdlib/cx.md §2.1–§2.3): in the link kit its
// arm of dispatch_call_fallback, so an executable whose closure names no `cx:`
// or `$cx-` name links none of it — the linter, the schema compatibility and
// inference walks, diff / patch / merge (cx-private#2008). Outside the kit
// dispatch_call_fallback calls it directly and this installs nothing.
@[export: 'cx_ring1_cxmod']
fn ring1_cxmod() {
	$if cx_kit ? {
		g_cx_module_env = cx_module_stdlib_builtin_env
	}
}

// cx-stdlib/table (spec/03-approved/stdlib/table.md §3–§6): in the link kit its
// arm of dispatch_call_fallback and of try_stdlib_builtin_env, so an executable
// whose closure names no `$table-` native (the module's bodies are those
// natives, so a closure that imports cx-stdlib/table names them) links none of
// it — pivot, the windows, resample, the as-of join, the missing-value verbs
// and their aggregate dispatch (cx-private#2008). Outside the kit both call it
// directly and this installs nothing.
@[export: 'cx_ring1_table']
fn ring1_table() {
	$if cx_kit ? {
		g_table_env = table_stdlib_builtin_env
	}
}
