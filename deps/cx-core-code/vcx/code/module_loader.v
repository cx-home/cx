@[has_globals]
module code

import cx
import crypto.sha256
import sync
import crypto.blake3
import crypto.sha512
import encoding.base64
import os

// module_loader.v — two-pass module load + cx.lock SRI verification
// per spec/03-approved/core/lockfile.md §4.4 (Phase 2.13 + 2.14 partial).
//
// This is the Phase 2.13 + 2.14 standalone evaluator surface — it
// builds on the Phase 2.12 Part 3 AST + parser foundations:
//
//   - LibNode + parse_lib    (vcx/cx/lib_node.v + vcx/cx/lib_parser.v)
//   - DefNode + parse_def    (vcx/cx/def_node.v + vcx/cx/def_parser.v)
//   - ConstNode + parse_const(vcx/cx/const_node.v + vcx/cx/const_parser.v)
//   - Lockfile reader        (vcx/cx/lockfile_reader.v)
//
// What this file provides:
//
//   - `pub struct Module` — the in-memory representation of a loaded
//     module: name + defs map + consts map (in topological evaluation
//     order) + libs list. All symbols are exposed as public for now;
//     `:scope public/private` enforcement is Phase 2.15 territory.
//
//   - `pub struct ModuleTable` — the loader's working state: the map
//     of resolved modules by name + the in-flight set used for cycle
// detection across cross-module imports.
//
//   - `pub fn load_module(source, name, mut table) !&Module` — main
// entry. Runs the two-pass load:
//
//       Pass 1: declaration registration. Walks the source string
//               scanning top-level `[?lib]`/`[?def]`/`[?const]`
//               directives, parsing each into its AST node and
//               registering it in the module's binding tables.
//       Pass 2: topological const evaluation. Builds the reference
//               graph over `[?const]` declarations (edge `A → B`
//               iff A's value_source references B by bareword
//               token), topologically sorts, and reorders the
//               module's `const_order` slot. Lazy consts are
//               registered as thunks (not actually evaluated here —
//               full cx.ProgramExpr evaluation is the Phase 2.x graft).
//       Pass 3: module is callable — the constructed `&Module` is
//               returned and registered in `table.modules`.
//
//   - `pub fn resolve_lib(node, mut table) !&Module` — recursive
//     transitive module resolution. Handles the three resolver
// shapes:
//
//       - file_path        : reads the file from disk (relative paths
//                            resolved against table.base_dir).
//       - registered_name  : looks up the source in
//                            `table.registered_sources` (the test
//                            harness pre-registers cx-stdlib /
//                            synthetic fixtures here).
//       - https_url        : the Phase-2.14 graft (register R3.12,
//                            RULED (b) 2026-08-09): lockfile-pinned
//                            resolution — cx.lock entry REQUIRED
//                            (else MODULE_UNPINNED/CXER0211); bytes
//                            from the in-memory registry seam, the
//                            on-disk (url, sri) cache, or a live TLS
//                            GET (http-client pack); verified against
//                            the pinned sri (mismatch = CXER0209,
//                            never cached).
//
//     Cycle detection: the function adds the requested module name to
//     `table.in_flight` before recursing; if a recursive resolve_lib
//     re-enters for a name already in the set, MODULE_CYCLE_DETECTED
//     is raised carrying the cycle path (surfaces as `CXER0210` at
// the loader boundary).
//
//   - `pub fn verify_sri(integrity, content) !bool` — verifies a
//     `<algo>-<base64-of-binary-digest>` SRI string against the given
//     content bytes per spec/03-approved/core/lockfile.md §4.4. Accepts `sha384` /
//     `sha512`. Returns true on match. Malformed SRI shape raises
//     `MODULE_SRI_MALFORMED`. Mismatched digest raises
//     `MODULE_SRI_MISMATCH` (surfaces as `CXER0209` at the loader
//     boundary).
//
// Scope simplifications at Phase 2.13 + 2.14 partial — the fetch/cache/
// lockfile items CLOSED by the Phase-2.14 graft (register R3.12, RULED (b)
// 2026-08-09):
//
//   - HTTPS fetch: LIVE (module_fetch_https_live, http-client pack; TLS
//     always on; net-capability-gated; engines without the pack refuse
//     loudly and keep cache/registry loads).
//   - On-disk module cache: LIVE ((url, sri)-keyed per lockfile.md §5;
//     $CX_MODULE_CACHE override; verified bytes only).
//   - `:scope public/private` visibility enforcement landed at Phase
//     2.15 — see `is_def_public` / `is_const_public` / `lookup_def` /
//     `lookup_const` below, plus the `:only` selective-import check
//     wired into `resolve_lib`. Module-private is the default per
// importers must use a `:scope public` symbol or
//     receive `MODULE_SYMBOL_NOT_PUBLIC`. (No CXER0* wire code is
//     allocated for visibility violations currently — the Module-
//     system range CXER0204..CXER0215 is fully claimed; a future
//     spec amendment may add CXER0216+ for this case.)
//   - Full cx.ProgramExpr evaluation of const bodies is the Phase 2.x
//     cx.ProgramExpr graft — consts are sorted topologically here but
//     not actually evaluated; their value_source bytes are kept on
//     ConstNode and the topological order is exposed via
//     `Module.const_order` so a downstream evaluator can walk them
//     in dependency order.
//   - Lockfile-driven SRI verification: LIVE — the loader lazily reads
//     `<base_dir>/cx.lock` (module_lock_load; malformed/unknown-schema
//     refuses CXER0212) and looks up entries by literal name
//     (module_lock_entry, lockfile.md §4.1/§4.3.1); HTTPS-resolved
//     entries verify on every load.
//
// Cross-references:
//   - spec/03-approved/core/lockfile.md §4.4 (SRI integrity format)
//   - vcx/code/match_eval.v (Phase 2.7-standalone pattern — same
//     "standalone evaluator surface" convention applied here)

// ── Errors ────────────────────────────────────────────────────────────────────

// MODULE_* error-code constants. The loader surfaces these as
// `error('MODULE_*: …')`; the dispatcher-integration follow-up maps
// them to the canonical `CXER0*` spec error codes.
//
// MODULE_UNPINNED — an HTTPS-resolved module has no matching cx.lock
// entry (or the entry lacks the required sri). Surfaces as CXER0211
// E_LIB_UNPINNED at the boundary. (MODULE_HTTPS_FETCH_DEFERRED is
// RETIRED — the Phase-2.14 graft made the fetch real.)
//
// MODULE_CYCLE_DETECTED — the in-flight set already contained the
// requested module name when a recursive resolve_lib call entered.
// Surfaces as CXER0210 E_LIB_IMPORT_CYCLE at the boundary.
//
// MODULE_SRI_MALFORMED — the SRI string did not have the
// `<algo>-<base64>` shape per spec/03-approved/core/lockfile.md §4.4 / W3C SRI.
//
// MODULE_SRI_MISMATCH — the SRI algo + base64 shape is well-formed
// but the computed digest of the supplied content bytes did not
// match. Surfaces as CXER0209 E_LIB_INTEGRITY_MISMATCH at the
// boundary.
//
// MODULE_UNKNOWN_REGISTERED — a registered-name resolver did not
// have a corresponding entry in `ModuleTable.registered_sources`.
//
// MODULE_FILE_NOT_FOUND — a file-path resolver could not be read
// from disk under `ModuleTable.base_dir`.
//
// MODULE_SYMBOL_NOT_PUBLIC — a cross-module symbol lookup
// (`lookup_def` / `lookup_const` / `[?lib … :only (name)]`) named a
// symbol that exists in the target module but is module-private
// per (default visibility). The error message names
// both the owning module and the requested symbol. No CXER0* wire
// code is allocated for this case currently (module-system range
// CXER0204..CXER0215 is full).
//
// MODULE_SYMBOL_NOT_FOUND — a cross-module symbol lookup named a
// symbol that does not exist in the target module's defs / consts
// tables at all. Distinct from the not-public case so callers can
// distinguish "no such name" from "name exists but is private".

// ── Structs ───────────────────────────────────────────────────────────────────

// Module is the in-memory representation of a successfully loaded
// module. After `load_module` returns, the
// caller can:
//
//   - look up a `[?def]` by name in `defs`,
//   - look up a `[?const]` by name in `consts` (the value_source is
//     verbatim; structural evaluation is the Phase 2.x graft),
//   - inspect the declared `[?lib]` imports in `libs` to walk the
//     transitive graph,
//   - walk `const_order` to evaluate consts in topological order
//     (Phase 2.x graft point).
//
// All defs / consts are stored regardless of `:scope`; visibility
// enforcement is Phase 2.15 territory. The `scope` slot on the
// node is preserved on the AST.
pub struct Module {
pub mut:
	name        string
	source      string
	defs        map[string]cx.DefNode
	consts      map[string]cx.ConstNode
	libs        []cx.LibNode
	// const_order is the topologically-sorted list of `[?const]` names
	// A downstream evaluator MUST walk this list
	// in order when computing eager const values to honour the const-
	// to-const reference graph.
	const_order []string
	// const_order_lazy (cx-core-code#378): a heads-only load leaves the
	// toposort to the module's first const pass (module_const_order_ready):
	// the sort follows each const through the defs it calls, parsing each
	// def's text, and for connector's c--adapter-table that walk parsed much
	// of the module at every load (4.7 MB allocated, ~8 ms) for consts the
	// load never evaluates. const_order holds the names, unsorted, until then.
	const_order_lazy bool
	// const_order_file (cx-core-code#439): where a heads-only load filled from
	// its cached image keeps the sorted const order beside that image; the
	// first const pass reads it there, or sorts and writes it ('' = no cache)
	const_order_file string
	// dir is the directory a path-form module was read from ('' for a
	// registered/bundled/in-memory one): its own `./` imports resolve
	// against it (code.md §12.1, cx-private#1604).
	dir         string
	// label is the resolver as the importer wrote it (`./rt.cx`) when the
	// table key is the resolved path — what an err's `module=` names.
	label       string
	// scope is the module's lexical Scope (its bare defs + consts + the prefixed
	// members of its own imports), built once on first import and shared by all
	// importers — a member's body resolves its free names here (#19/#22). nil
	// until ensure_module_scope builds it.
	scope &Scope = unsafe { nil }
	// heads: a compacted module's defs (cx-private#1977) — `defs` is empty and
	// each def is a DefHead (module_compact.v); every reader goes through the
	// accessors there (def_names / has_def / def_head / def_full).
	heads   map[string]&DefHead
	compact bool
	// rest: a built executable's defs whose heads stay in the module image
	// (HeadsRest, module_image.v; cx-home/cx-core-code#268) — nil everywhere
	// else. The accessors read both.
	rest &HeadsRest = unsafe { nil }
	// purity_deferred: the static purity check (#1298) did not run at load —
	// a bundled module loaded heads-only (module_load_heads_only) — so each def
	// is checked when it is materialised (module_def_purity_check), against
	// the modules its [?lib]s resolved to (import_mods, call prefix → module).
	purity_deferred bool
	import_mods     map[string]&Module
	// lazy_st: the program state this module's scope was built in — a lazy
	// import (module_lazy_import.v, cx-core-code#378 P1) the purity check of
	// one of its defs reaches is loaded through it; nil until then
	lazy_st &ProgramState = unsafe { nil }
	// path_checked: a path-form module (`[?lib './x.cx']`) loaded heads-only
	// because this cx checked the same bytes before (cx-core-code#378) — its
	// defs are built lazily as a bundled module's are (module_def_lazy_ok).
	// path_mark: a path-form module loaded in full; its digest is recorded
	// once its scope is built — the load-time check AND each def's body parse
	// (CXER0212) passed (ensure_module_scope).
	path_checked bool
	path_mark    bool
	// scope_key is the digest of `source`, the key the module's Scope is
	// published under (module_scope_key); '' on a Module made elsewhere
	scope_key string
}

// ModuleTable is the loader's working state across a load_module
// call. The struct is intentionally cheap to construct (`mut t :=
// code.new_module_table()`); callers thread it through transitive
// resolve_lib calls so cycle detection sees the in-flight set.
//
// `modules` holds successfully-loaded modules keyed by the
// resolver_source string per spec/03-approved/core/lockfile.md §4.1.
//
// `in_flight` is the set of module names currently being loaded —
// the cycle-detection oracle.
//
// `registered_sources` is the in-memory map of registered-name
// resolvers → source. At Phase 2.14 partial this is the test-
// harness pre-population point for cx-stdlib + synthetic fixtures.
// The Phase 2.x graft replaces this with a real cx-stdlib bundle.
//
// `base_dir` is the filesystem directory against which relative
// file-path resolvers are resolved. Defaults to the current working
// directory.
//
// `lockfile` is the optional parsed Lockfile per Phase 2.12 Part 3
// — used to look up SRI hashes during HTTPS resolution. Optional;
// the loader handles missing lockfile gracefully (file-path and
// registered-name resolvers work without one).
pub struct ModuleTable {
pub mut:
	modules            map[string]&Module
	in_flight          map[string]bool
	in_flight_order    []string
	registered_sources map[string]string
	base_dir           string
	// https_rt: the last https bytes module_https_bytes answered came from
	// the module cache or the network — resolved at run time, not carried
	// (native_module_note, https://github.com/cx-home/cx-core-code/issues/358)
	https_rt           bool
	lockfile           ?cx.Lockfile
	// lock_probed: `<base_dir>/cx.lock` is loaded at most once per table
	// (Phase 2.14 graft); a harness-seeded `lockfile` sets this itself.
	lock_probed        bool
	// alias_modules maps an import call-prefix (`:as ALIAS` or the
	// derived last-segment, spec/03-approved/core/code.md §12.1.1) to the module it
	// resolved to. Populated by eval_lib at import time. The QName
	// call path consults this so a `[$alias:member]` reference to a
	// member that EXISTS but is module-private (or not entry-file
	// re-exported, §12.4.4) raises CXER0216 (E_VISIBILITY) — distinct
	// from CXER0213 (resolver matches no module).
	alias_modules      map[string]&Module
	// module_scopes caches each module's lexical Scope (keyed by module_scope_key: the digest of its text),
	// built once on first import and shared by all importers (#19/#22). Holds the
	// module's bare defs + consts + the prefixed members of its own imports.
	module_scopes      map[string]&Scope
	// importer_dirs is the stack of directories of the path-form modules
	// being loaded — the importing module's directory a nested `./` / `../`
	// `[?lib]` resolves against (code.md §12.1, cx-private#1604).
	importer_dirs      []string
	// compact_bundled: a bundled module this table loads is compacted once its
	// load is done (module_compact.v, cx-private#1977). Set on a program's own
	// table (new_env); a table a tool or a test builds keeps every DefNode.
	compact_bundled    bool
	// path_read: the keys of the path-form modules this table read off disk
	// (resolve_lib) — a load whose text a writer may edit between runs, so a
	// heads-only load of it waits for a checked digest (module_path_checked,
	// cx-core-code#378).
	path_read          map[string]bool
	// lazy_aliases: the program's transitive import prefixes whose module is
	// not loaded yet (cx-core-code#378 P1) — module_alias_get loads one at
	// its first read
	lazy_aliases map[string]&LazyImport
}

// g_program_dir is the directory of the program FILE the CLI runs ('' for
// `-e` and stdin): a top-level path-form `[?lib]` resolves against it, as
// code.md §12.1's resolver table says ("relative to importing module's
// directory") — never against the process working directory (#1604).
__global g_program_dir = ''

// set_program_dir records the running program file's directory (the CLI calls
// it once, before evaluation). A program rooted at module_bundle_root by its
// bundled path-form modules (set_bundled_modules: a `cx build --native`
// training run of a program FILE, cx-private#1934) stays there — its own
// modules are the carried ones, wherever the file sits.
pub fn set_program_dir(dir string) {
	if g_bundle_rooted {
		return
	}
	g_program_dir = dir
}

// module_importer_base answers the directory a relative path-form resolver
// is joined to: the importing module's directory while one is being loaded,
// else the table's own base, else the program file's directory, else '' (the
// working directory: `-e` and stdin programs have no file).
fn module_importer_base(table ModuleTable, importer_dir string) string {
	if importer_dir != '' {
		return importer_dir
	}
	if table.importer_dirs.len > 0 && table.importer_dirs.last() != '' {
		return table.importer_dirs.last()
	}
	if table.base_dir != '' {
		return table.base_dir
	}
	return g_program_dir
}

// module_lib_key is the table key of a `[?lib]` resolver seen from a module
// in `importer_dir` ('' = the current load context): a path-form resolver
// read from DISK is keyed by its resolved, normalized path, so two importers'
// `./m.cx` that name two files are two modules; every other resolver (a
// registered name, a hermetic in-memory path source, a URL) keys by its text.
pub fn module_lib_key(table ModuleTable, source string, importer_dir string) string {
	if !(source.starts_with('./') || source.starts_with('../') || source.starts_with('/')) {
		return source
	}
	if source in table.registered_sources {
		return source
	}
	base := module_importer_base(table, importer_dir)
	full := module_loader_full_path(source, base)
	key := os.norm_path(if os.is_abs_path(full) { full } else { os.join_path(os.getwd(), full) })
	// a built executable's bundled module wins over any file (cx-private#1951)
	if _ := module_bundled_source(key) {
		return key
	}
	// MIGRATION READING (cx-private#1604): a relative resolver with no file
	// beside its importer still reads the working-directory file the
	// pre-#1604 loader read, so the tree's `./scripts/x.cx`-from-the-root
	// imports keep loading while they move to importer-relative spellings.
	// The importer's file always wins when both exist (the spec's reading).
	if !os.is_abs_path(source) && !os.exists(key) {
		cwd_key := os.norm_path(os.join_path(os.getwd(), source))
		if os.exists(cwd_key) {
			return cwd_key
		}
	}
	return key
}

// new_module_table constructs an empty ModuleTable rooted at the
// caller-supplied base directory (or the empty string for "no
// filesystem access"). Convenience for the common test shape.
pub fn new_module_table() ModuleTable {
	return ModuleTable{
		modules:            map[string]&Module{}
		in_flight:          map[string]bool{}
		in_flight_order:    []string{}
		registered_sources: map[string]string{}
		base_dir:           ''
		alias_modules:      map[string]&Module{}
		module_scopes:      map[string]&Scope{}
	}
}

// register_source pre-populates a registered-name resolver → source
// mapping. Used by the test harness (and, eventually, by the cx-
// stdlib bundler) to make registered-name imports resolvable
// without filesystem or network access.
pub fn (mut t ModuleTable) register_source(name string, source string) {
	t.registered_sources[name] = source
}

// ── Visibility — :scope public/private (Phase 2.15) ─────────────────────────

// scope_is_public returns true iff the given `:scope` slot is the
// explicit string `"public"`. Per spec/03-approved/core/code.md §12.6,
// module-private is the default: a `[?def]` / `[?const]` with no
// `:scope` modifier OR with `:scope private` is private. Only the
// explicit `:scope public` opts a symbol into the import surface.
//
// The argument is the verbatim `?string` slot captured by
// `cx.parse_def` / `cx.parse_const`. The parser already validates
// the value is `"public"` or `"private"` (raising CXDEF_PARSE /
// CXCONST_PARSE on anything else), so this function only needs to
// distinguish public from everything-else-treated-as-private.
pub fn scope_is_public(scope ?string) bool {
	if s := scope {
		return s == 'public'
	}
	return false
}

// scope_is_platform: the third visibility (cx-private#1680, code.md §12.6) —
// a member a bundled platform or stdlib module may import and a program may
// not. SEC-1's resolve seam is the case it exists for: one module's internal
// verb called by another module at its effect point.
pub fn scope_is_platform(scope ?string) bool {
	if s := scope {
		return s == 'platform'
	}
	return false
}

// module_source_is_platform: the importers `scope=platform` admits — the
// bundled namespaces, which only the stdlib bundle registers. A program, a
// file module and a URL module are none of these.
pub fn module_source_is_platform(source string) bool {
	return source.starts_with('cx-platform/') || source.starts_with('cx-stdlib/')
}

// scope_visible_to reports whether a member with `scope` is visible to the
// importing module `importer` (its resolver source).
pub fn scope_visible_to(scope ?string, importer string) bool {
	return scope_is_public(scope) || (scope_is_platform(scope) && module_source_is_platform(importer))
}

// is_def_public returns true iff the named `[?def]` is declared
// `:scope public` in this module. False when the
// def is absent OR module-private (default).
pub fn (m Module) is_def_public(name string) bool {
	h := m.def_head(name) or { return false }
	return scope_is_public(h.scope)
}

// is_def_platform / is_const_platform: the member is `scope=platform`
// (cx-private#1680).
pub fn (m Module) is_def_platform(name string) bool {
	h := m.def_head(name) or { return false }
	return scope_is_platform(h.scope)
}

pub fn (m Module) is_const_platform(name string) bool {
	c := m.consts[name] or { return false }
	return scope_is_platform(c.scope)
}

// is_const_public returns true iff the named `[?const]` is declared
// `:scope public` in this module (matched to D12.4
// for `[?const]`). False when the const is absent OR module-private
// (default).
pub fn (m Module) is_const_public(name string) bool {
	if name !in m.consts {
		return false
	}
	c := m.consts[name] or { return false }
	return scope_is_public(c.scope)
}

// lookup_def returns the named `[?def]` for use by an importer
// (`requesting_module`). The visibility rule:
//
//   - Same-module reads (requesting_module == this module's name)
//     resolve regardless of `:scope` — the module's own code sees
//     all its own definitions.
//   - Cross-module reads require `:scope public` on the def;
//     otherwise MODULE_SYMBOL_NOT_PUBLIC is raised.
//
// MODULE_SYMBOL_NOT_FOUND is raised when the name is absent from
// the defs table entirely (distinct from the not-public case).
pub fn (m Module) lookup_def(name string, requesting_module string) !cx.DefNode {
	d := m.def_full(name) or {
		return error('MODULE_SYMBOL_NOT_FOUND: `[?def ${name}]` not declared in module `${m.name}`')
	}
	if requesting_module == m.name {
		return d
	}
	if !scope_visible_to(d.scope, requesting_module) {
		return error('MODULE_SYMBOL_NOT_PUBLIC: `[?def ${name}]` in module `${m.name}` is private (default — add `:scope public` to export) — referenced from module `${requesting_module}`')
	}
	return d
}

// lookup_const returns the named `[?const]` for use by an importer
// (`requesting_module`). Same visibility rule as `lookup_def`: own-
// module reads ignore `:scope`; cross-module reads require `:scope
// public`. Errors: MODULE_SYMBOL_NOT_FOUND / MODULE_SYMBOL_NOT_PUBLIC.
pub fn (m Module) lookup_const(name string, requesting_module string) !cx.ConstNode {
	c := m.consts[name] or {
		return error('MODULE_SYMBOL_NOT_FOUND: `[?const ${name}]` not declared in module `${m.name}`')
	}
	if requesting_module == m.name {
		return c
	}
	if !scope_visible_to(c.scope, requesting_module) {
		return error('MODULE_SYMBOL_NOT_PUBLIC: `[?const ${name}]` in module `${m.name}` is private (default — add `:scope public` to export) — referenced from module `${requesting_module}`')
	}
	return c
}

// public_def_names returns the sorted list of `[?def]` names this
// module exports per `:scope public`. Convenience for tooling and
// the import-surface diff at module-load time.
pub fn (m Module) public_def_names() []string {
	mut out := []string{}
	for name in m.def_names() {
		if m.is_def_public(name) {
			out << name
		}
	}
	out.sort()
	return out
}

// public_const_names returns the sorted list of `[?const]` names
// this module exports per `:scope public`. Convenience for tooling
// and the import-surface diff at module-load time.
pub fn (m Module) public_const_names() []string {
	mut out := []string{}
	for name, c in m.consts {
		if scope_is_public(c.scope) {
			out << name
		}
		_ = c
	}
	out.sort()
	return out
}

// ── The shared Pass-1 PARSE (RULED: GRADER-1, #1515) ────────────────────────
//
// Pass 1's products — the scanned directives and the `cx.LibNode` /
// `cx.DefNode` / `cx.ConstNode` trees they parse to — are pure functions of the
// SOURCE BYTES. The fixture grader paid for them once per CASE: every case
// built its own env, every env loaded the same stdlib closure, and each load
// re-scanned and re-parsed the same bytes, so the per-case cost tracked the
// case ORDINAL rather than the case.
//
// They now come from a process-wide cache keyed by (module name, source hash),
// filled on the first load. Everything that carries STATE is still constructed
// per case, exactly as `new_env`'s comments require: the `ModuleTable`, each
// `Module`'s scope, the evaluated consts, the Ring-2 registries, the prof/sched
// globals. Nothing here touches `new_env`'s isolation and no fixture changes —
// a parse result is an immutable value, and a caller receives its own map so it
// cannot tell one was shared. Only `load_module` ever writes a Module's `defs`,
// `consts` or `libs` (three lines, all in Pass 1 below); every other reader in
// the tree reads them.
//
// A parse that FAILS is not cached: a `[?def]` that does not parse, or a
// duplicate name (CXER0205), re-raises from the bytes every time. The failure
// path is rare and its cost is a fixture's, not a run's.
//
// The lock is a real initialized mutex built in the module's `init()`, and it
// is there rather than absent because module resolution is reachable from a
// THREADED process — a serving xap evaluates programs per request — where a
// mutable map read and written by two threads is a data race whatever the
// grader's own single thread does. A zeroed value-typed `sync.Mutex` global is
// not a usable pthread mutex on Darwin (the note in `vcx/arrow/arrow.v`), which
// is why this is a pointer filled by `init()`.
struct ModuleParse {
	libs   []cx.LibNode
	defs   map[string]cx.DefNode
	consts map[string]cx.ConstNode
	// heads: a heads-only load's defs (cx-private#1977); a DefHead is never
	// written after it is built, so the cache and every module share them
	heads map[string]&DefHead
}

__global (
	g_module_parse      map[string]ModuleParse
	g_module_parse_seen map[string]bool
	g_module_parse_mu   &sync.Mutex
)

// module_parse_cache_init makes the cache usable before any thread can exist.
// Called from the `code` module's `init()` (vcx/code/stdlib_codec.v).
fn module_parse_cache_init() {
	g_module_parse_mu = sync.new_mutex()
	// _vinit made both maps live: empty them in place (a second make was 3,688
	// bytes of every start-up, cx-private#2068)
	g_module_parse.clear()
	g_module_parse_seen.clear()
}

// module_parse_key is (module name, source hash) — the name so two modules with
// identical bytes keep their own entry (the duplicate-name diagnostic names the
// module), the hash so an edited file re-parses. The separator cannot occur in
// either part.
fn module_parse_key(name string, source string) string {
	return '${name}\x00${module_source_digest(source)}'
}

// module_source_digest is the sha256 of a module's text, hashed where the text
// is (cx-private#1934): `source.bytes()` copied the whole text first, a second
// copy of every module at every load.
fn module_source_digest(source string) string {
	g_module_digests++
	return sha256.sum256(unsafe { source.str.vbytes(source.len) }).hex()
}

// g_module_digests counts the module texts hashed (module_source_digest)
__global g_module_digests = u64(0)

// g_module_cx_identity is this cx binary's identity for the record: a digest
// of its path, size and modification time (a rebuilt cx checks every module
// again). '' until first asked.
__global g_module_cx_identity = ''

// module_scope_key is what a module's Scope is published under in the module
// table (ensure_module_scope): the digest of its text. Two modules with one
// text share one Scope, as when the text itself was the key — but a string
// key is cloned into the map, so that kept a third copy of every module's
// text for the life of the process (cx-private#1934).
fn module_scope_key(mod &Module) string {
	return if mod.scope_key != '' { mod.scope_key } else { module_source_digest(mod.source) }
}

// module_parse_fill copies a cached parse into `mod` and answers whether there
// was one. The copy is made UNDER the lock and is the module's own, so the
// cache's maps are never handed out: only `load_module`'s Pass 1 writes a
// Module's `defs` / `consts` / `libs`, and this keeps that true of the cache too.
fn module_parse_fill(key string, mut mod Module) bool {
	g_module_parse_mu.@lock()
	defer {
		g_module_parse_mu.unlock()
	}
	p := g_module_parse[key] or { return false }
	mod.libs = p.libs.clone()
	mod.defs = p.defs.clone()
	mod.consts = p.consts.clone()
	mod.heads = p.heads.clone()
	return true
}

// module_parse_store records a SUCCESSFUL parse under its key, keeping its own
// copy so a caller's map and the cache's never alias. The copy is kept from the
// SECOND parse of a key on (cx-core-code#124): a program that imports a module
// once — every `cx run` — parses it once and never reads the cache, so a copy
// made at the first parse was resident memory nothing used; the grader's
// second case of a module records it, and every later case reads it.
fn module_parse_store(key string, libs []cx.LibNode, defs map[string]cx.DefNode, consts map[string]cx.ConstNode, heads map[string]&DefHead) {
	g_module_parse_mu.@lock()
	defer {
		g_module_parse_mu.unlock()
	}
	if key !in g_module_parse_seen {
		g_module_parse_seen[key] = true
		return
	}
	g_module_parse[key] = ModuleParse{
		libs:   libs.clone()
		defs:   defs.clone()
		consts: consts.clone()
		heads:  heads.clone()
	}
}

// ── Public entry: load_module ────────────────────────────────────────────────

// load_module runs the two-pass load over the
// given source string. The returned `&Module` is also registered
// in `table.modules` under `name` so transitive resolution sees
// it.
//
// Pre-condition: `name` is NOT already in `table.in_flight`. If
// `name` is in flight when this function is called, the loader is
// in the middle of a cyclic import — see `resolve_lib` which
// raises MODULE_CYCLE_DETECTED. Direct callers wanting cycle-
// safety should funnel through `resolve_lib` rather than calling
// `load_module` recursively themselves.
pub fn load_module(source string, name string, mut table ModuleTable) !&Module {
	if name in table.modules {
		// Already loaded — idempotent. Return the cached pointer.
		return table.modules[name] or { return error('MODULE_INTERNAL: lost cached module ${name}') }
	}
	if table.in_flight[name] {
		// This branch is normally reached via resolve_lib; surface
		// the cycle path for the error message.
		path := module_loader_cycle_path(table, name)
		return error('MODULE_CYCLE_DETECTED: ${path}')
	}
	table.in_flight[name] = true
	table.in_flight_order << name
	t_load := start_trace_t()
	defer {
		table.in_flight.delete(name)
		// pop the last entry (LIFO; load_module respects nesting)
		if table.in_flight_order.len > 0 && table.in_flight_order.last() == name {
			table.in_flight_order = table.in_flight_order[..table.in_flight_order.len - 1]
		}
	}

	// ── Pass 1: declaration registration ─────────────────────────────────
	//
	// The scan and the three parses are pure functions of `source`, so they run
	// ONCE PER PROCESS per (name, source hash) and every later load of the same
	// bytes takes its own copy of the answer (RULED: GRADER-1, #1515). What the
	// cache holds is the parse; what this function still builds per call is the
	// `Module` — and Pass 2's const order, Pass 2b's purity verdict and the
	// `[?lib]` recursion below all run every time.
	t_digest := start_trace_t()
	// a built executable's carried text is keyed by the digest its image
	// carries (module_carried_digest, cx-core-code#268): hashing it read every
	// page of the text at the start
	// and a plain `cx` run's bundled text by the digest kept beside its image
	// (module_bundled_digest, cx-core-code#456): hashing it read every page too
	digest := module_carried_digest(name, source) or {
		module_bundled_digest(name, source) or { module_source_digest(source) }
	}
	start_trace_mark('module digest', name, t_digest)
	mut mod := &Module{
		name:        name
		source:      source
		scope_key:   digest
		defs:        map[string]cx.DefNode{}
		consts:      map[string]cx.ConstNode{}
		libs:        []cx.LibNode{}
		const_order: []string{}
	}
	// cx-private#1977: a bundled module a program's table loads keeps heads
	// only — each [?def] is parsed, its DefHead kept and its DefNode dropped
	// at once, and the purity check waits for the def's materialisation
	// (module_load_heads_only says when, and why the verdict is the same).
	heads_only := module_load_heads_only(table, name, source, digest)
	if heads_only {
		mod.compact = true
		mod.heads = map[string]&DefHead{}
		mod.path_checked = table.path_read[name] && !module_is_build_payload(name, source)
	}
	pkey := if heads_only { '${name}\x00${digest}\x00heads' } else { '${name}\x00${digest}' }
	mut filled := module_parse_fill(pkey, mut mod)
	mut phase := 'module parse'
	if !filled && heads_only {
		// a built executable's module, its heads carried already parsed
		// (module_image.v, cx-private#2051): nothing of the text is parsed
		if module_image_fill(name, source, digest, mut mod)! {
			filled = true
			phase = 'module decode'
		} else if module_image_cache_fill(name, source, digest, mut mod) {
			// a plain `cx` run's bundled module, its heads image kept on disk
			// (module_image_cache.v, cx-core-code#439)
			filled = true
			phase = 'module decode cached'
			ipath := module_image_cache_path(name, digest)
			if ipath != '' {
				mod.const_order_file = ipath + '.order'
			}
		}
	}
	if !filled {
		// #1821 §6: a scan refusal names the module it is about.
		directives := module_scan_named(source, name)!
		for d in directives {
			match d.kind {
				.lib {
					n := module_parse_lib(name, d.text)!
					mod.libs << n
				}
				.def {
					// a heads-only load parses the head and leaves the body
					// in the text (cx-private#1977)
					n := if heads_only {
						cx.parse_def_head(d.text) or {
							return error('MODULE_PARSE: [?def] parse failed in module `${name}`: ${err}')
						}
					} else {
						module_parse_def(name, d.text)!
					}
					if mod.has_def(n.name) || n.name in mod.consts {
						return error('MODULE_DUPLICATE_NAME: `${n.name}` declared more than once in module `${name}` (CXER0205)')
					}
					if heads_only {
						mod.heads[n.name] = module_def_head(mod, n, d.start, true)
					} else {
						mod.defs[n.name] = n
					}
				}
				.const_ {
					n := cx.parse_const(d.text) or {
						return error('MODULE_PARSE: [?const] parse failed in module `${name}`: ${err}')
					}
					if mod.has_def(n.name) || n.name in mod.consts {
						return error('MODULE_DUPLICATE_NAME: `${n.name}` declared more than once in module `${name}` (CXER0205)')
					}
					mod.consts[n.name] = n
				}
			}
		}
		// Reached only when every directive parsed and no name was declared
		// twice: a refusal above returns, so nothing records a failed parse.
		module_parse_store(pkey, mod.libs, mod.defs, mod.consts, mod.heads)
	}

	start_trace_mark(phase, name, t_load)

	// ── Recursive transitive resolution of `[?lib]` directives ───────────
	// Per this happens at Pass 1 (declaration
	// registration); we recurse into resolve_lib here so any
	// transitive cycle surfaces before Pass 2.
	if os.is_abs_path(name) && name !in table.registered_sources {
		mod.dir = os.dir(name)
	}
	table.importer_dirs << mod.dir
	for lib in mod.libs {
		// cx-core-code#378 P1: a heads-only module's import by name is bound,
		// not loaded — it loads at its first read (module_lazy_import.v)
		if heads_only && module_import_lazy_ok(lib) {
			continue
		}
		resolve_lib(lib, mut table) or {
			table.importer_dirs.delete_last()
			// Propagate cycle / parse / fetch errors with module
			// context attached for easier debugging.
			return error(module_lib_resolve_failed(name, '${err}'))
		}
	}
	table.importer_dirs.delete_last()

	// ── Pass 2: topological const ordering ──────────────────────────────
	if heads_only && !lazy_consts_off && mod.consts.len > 0 {
		mut cnames := mod.consts.keys()
		cnames.sort()
		mod.const_order = cnames
		mod.const_order_lazy = true
	} else {
		mod.const_order = module_loader_toposort_consts(mod.consts, mod.defs, module_sort_heads(mod)) or {
			return error('MODULE_CONST_CYCLE: in module `${name}`: ${err}')
		}
	}

	// ── Pass 2b: the static purity check (#1298) ─────────────────────────
	//
	// It ran for PROGRAM-level `[?def]`s at eval_def and for nothing else, so
	// the LARGER surface — the stdlib and every `[?lib]` import — carried
	// declared purity the engine had never verified. A module def calling an
	// impure sibling loaded and EXPORTED as pure, and every consumer that
	// relies on the label (`journal fold` / `snapshot` reducers, `validate`,
	// `simulate`, the `[returns …]`-pure surfaces) trusted it. The same
	// program text at the top level was refused: a guarantee that depended on
	// where the author put the def.
	//
	// It runs HERE — after Pass 1 registered every declaration and the
	// `[?lib]` recursion resolved every import — because both are inputs: a
	// sibling call resolves against `mod.defs`, and an imported call against
	// the imported module's own declared purity.
	if heads_only {
		mod.purity_deferred = true
		for lib in mod.libs {
			if im := table.modules[module_lib_key(table, lib.resolver_source, mod.dir)] {
				mod.import_mods[module_call_prefix(lib)] = im
			}
		}
	}
	mut pdefs := []&cx.DefNode{cap: mod.defs.len}
	mut dnames := mod.defs.keys()
	dnames.sort()
	for dn in dnames {
		pdefs << unsafe { &mod.defs[dn] }
	}
	if pdefs.len > 0 {
		imported := module_imported_purities(mod, table)
		checker := new_module_purity_checker(pdefs, imported)
		checker.check_all() or {
			return error('MODULE_PURITY: in module `${name}`: ${err.msg()}')
		}
	}

	// ── Pass 3: module callable ──────────────────────────────────────────
	if table.compact_bundled && !mod.compact {
		module_compact(mut mod)
	}
	// cx-core-code#378: a path-form module read off disk that passed the whole
	// load-time check above records its digest once its scope is built (each
	// def's body parsed, ensure_module_scope), so the next load of the same
	// bytes by this cx is heads-only (module_load_heads_only).
	if !heads_only && table.compact_bundled && table.path_read[name] {
		mod.path_mark = true
	}
	// a def's purity reads the modules it calls into: one that imports a
	// path-form module (a text that may change under the same digest of this
	// one) keeps the eager build, each def purity-checked at [?lib]
	if mod.path_checked {
		for lib in mod.libs {
			if lib.resolver_kind == .file_path {
				mod.path_checked = false
				break
			}
		}
	}
	start_trace_mark('module load', name, t_load)
	table.modules[name] = mod
	return mod
}

// module_imported_purities answers, for ONE loaded module, the declared purity
// of every member of every module it imports, keyed call-prefix -> member. It
// is the SINGLE HOME for that map (#1488): the module purity checker reads it
// to classify an imported call (#1298), and the impure-registration parity gate
// reads it to resolve the same edge — so the gate cannot drift from the
// classification it guards by building its own view of the imports.
pub fn module_imported_purities(m &Module, table ModuleTable) map[string]map[string]cx.Purity {
	mut imported := map[string]map[string]cx.Purity{}
	for lib in m.libs {
		im := table.modules[module_lib_key(table, lib.resolver_source, m.dir)] or { continue }
		mut members := map[string]cx.Purity{}
		for mn in im.def_names() {
			if h := im.def_head(mn) {
				members[mn] = h.purity
			}
		}
		imported[module_call_prefix(lib)] = members.move()
	}
	return imported
}

// module_unknown_registered_error builds the CXER0213 refusal for a
// registered-name resolver that names no module. code.md §12.1's code table
// spells the sentence this restores — "module resolver ‹resolver› matches no
// module" — and the old text ("registered name `x/ux` has no in-memory
// source") said the opposite of what it meant: it read as a module this build
// had left out, and #1197 was opened on exactly that reading of `x/ux`.
//
// No such state exists. The bundled source embeds are DATA and
// profile-invariant (stdlib_bundle.v, I4 #651/#516): every name in
// `bundled_stdlib_names()` is registered in every
// profile, so a name absent from `registered_sources` is unknown, never
// unbuilt. When a bundled namespace carries the same last segment — the
// `cx-stdlib/` / `cx-platform/`
// prefixes of code.md §12.1's "Bundled namespaces" paragraph — the message
// names that spelling, which is the whole distance between the two readings.
//
// A RETIRED name (RULED: RS-4 — `cx-xap`, `cx-fabric`, and since D45a the
// eleven `cx-x/<name>` experimental-tier names) is the one case where
// the loader knows the exact spelling that replaced the resolver, so it says
// that and nothing else: the name was retired, here is the import, and here
// is the one command that rewrites every site. The table is
// `retired_bundled_names()`, which `cx --migrate-namespace --retired` reads
// too, so the refusal and the sweep name the same spelling.
// module_platform_absent_error is the refusal of a platform-group module in an
// artifact that carries no platform code (cx-private#1581).
fn module_platform_absent_error(name string) IError {
	return error('MODULE_UNKNOWN_REGISTERED: `${name}` is a platform-group module and this artifact carries no platform code (the cli / embed profile) — run it with the platform cx (CXER0213)')
}

// module_registered_refusal answers the loader's message for a registered-name
// [?lib] the run refuses, in the run's order — a platform-group module in an
// artifact with no platform code, a cx.lock in `lock_dir` that does not read,
// a name that matches no module — and none for a name the run resolves (a
// bundled module, a codec surface, a name the cx.lock maps). `cx build`
// refuses such a [?lib] with the run's sentence (cx-core-code#267): before, it
// carried nothing for it and wrote OUT, whose own refusal then differed from
// `cx PROG.cx`'s (the kit's image bundles no module source, so its sentence
// lost the bundled spelling the run names).
pub fn module_registered_refusal(name string, lock_dir string) ?string {
	if name.starts_with('cx-platform/') && !platform_code_present() {
		return module_platform_absent_error(name).msg()
	}
	mut t := new_seeded_module_table()
	t.base_dir = lock_dir
	module_lock_load(mut t) or { return err.msg() }
	if _ := module_lock_entry(t, name) {
		return none
	}
	if name in t.registered_sources {
		return none
	}
	return module_unknown_registered_error(name, t.registered_sources).msg()
}

fn module_unknown_registered_error(name string, registered map[string]string) IError {
	if to := retired_bundled_names()[name] {
		return error('MODULE_UNKNOWN_REGISTERED: module resolver `${name}` matches no module: the namespace `${name}` was retired (RS-4) — import `${to}` instead (`cx --migrate-namespace --retired -w FILE...` rewrites every site) (CXER0213)')
	}
	segment := name.all_after_last('/')
	mut bundled := []string{}
	for key in registered.keys() {
		if key != name && key.all_after_last('/') == segment {
			bundled << key
		}
	}
	bundled.sort()
	if bundled.len > 0 {
		spellings := bundled.map('`${it}`').join(', ')
		return error('MODULE_UNKNOWN_REGISTERED: module resolver `${name}` matches no module; this build bundles ${spellings} under that name (bundled module sources are profile-invariant, so the spelling differs, not the build) (CXER0213)')
	}
	return error('MODULE_UNKNOWN_REGISTERED: module resolver `${name}` matches no module: no bundled namespace carries that name and no source is registered under it (CXER0213)')
}

// ── What THIS build contains (cx-private#1813 §21; RULED: GAPS-1) ────────────
//
// Every bundled module SOURCE is embedded in every profile (stdlib_bundle.v:
// "module-loader source embeds are DATA and profile-invariant"), but the
// NATIVES a module's bodies bottom out in are compiled in by profile: the nine
// local-effect packs behind `-d cx_no_pack_<pack>` (the `_notd_cx_no_pack_*`
// files) and the Ring-2 natives behind `-d cx_platform`. So an embed build
// listed `cx-stdlib/io`, resolved it, and answered the first call with
// `no callable "io-exists"` — an internal native's name, read as a missing
// function rather than a missing capability of the build
// (cx-home/cx-examples#16). What the build contains is read here off the SAME
// defines that compile the natives out — never a second hand-kept list — and
// `cx stdlib list` and the loader's import refusal both ask these functions.

// build_packs_off lists the local-effect packs compiled OUT of this artifact,
// probed from the `-d cx_no_pack_*` gates that exclude them (the order is the
// §4 enumeration's). `cx -v`'s profile line reads the same list.
pub fn build_packs_off() []string {
	mut off := []string{}
	$if cx_no_pack_io ? {
		off << 'io'
	}
	$if cx_no_pack_env ? {
		off << 'env'
	}
	$if cx_no_pack_process ? {
		off << 'process'
	}
	$if cx_no_pack_time ? {
		off << 'time'
	}
	$if cx_no_pack_random ? {
		off << 'random'
	}
	$if cx_no_pack_log ? {
		off << 'log'
	}
	$if cx_no_pack_term ? {
		off << 'term'
	}
	$if cx_no_pack_http_client ? {
		off << 'http-client'
	}
	$if cx_no_pack_sched ? {
		off << 'sched'
	}
	$if cx_no_pack_ffi ? {
		off << 'ffi'
	}
	return off
}

// build_has_platform answers whether the Ring-2 platform natives are compiled
// in (`-d cx_platform`, the platform profile).
pub fn build_has_platform() bool {
	$if cx_platform ? {
		return true
	}
	return false
}

// BuildComposition is what an artifact composes, as the two facts the `-d`
// gates decide: the local-effect packs compiled out and whether the platform
// natives are in. build_composition() reads THIS artifact's; a test states any
// other profile's, so the embed and cli answers are pinned from every build.
pub struct BuildComposition {
pub:
	packs_off []string
	platform  bool
}

// build_composition is this artifact's composition, read off its own gates.
pub fn build_composition() BuildComposition {
	return BuildComposition{
		packs_off: build_packs_off()
		platform:  build_has_platform()
	}
}

// profile names the composition's §4 profile: platform (`-d cx_platform`),
// cli (every pack in), embed (all ten out), else custom.
pub fn (c BuildComposition) profile() string {
	if c.platform {
		return 'platform'
	}
	if c.packs_off.len == 0 {
		return 'cli'
	}
	if c.packs_off.len == 10 {
		return 'embed'
	}
	return 'custom'
}

// build_profile names this artifact's §4 profile.
pub fn build_profile() string {
	return build_composition().profile()
}

// module_partial_packs are the packs that are only PART of their module: the
// `time` pack is the six clock reads alone (RULED: TIMEP-1), and the module's
// clock-free half is composed into every profile, so `cx-stdlib/time` stays
// importable where the pack is out and only its clock reads are missing.
const module_partial_packs = {
	'time': 'clock reads'
}

// module_not_in answers, for a bundled resolver whose natives the composition
// compiles out WHOLE, the clause naming what is missing and the build that
// carries it; none when the composition contains the module. A local-effect
// pack's natives are the module of the pack's own name (`cx-stdlib/<pack>`, the
// I4 pack set, RULED R2); the cli and platform profiles carry every pack.
pub fn (c BuildComposition) module_not_in(name string) ?string {
	if !name.starts_with('cx-stdlib/') {
		return none
	}
	short := name.all_after('cx-stdlib/')
	if short in module_partial_packs || short !in c.packs_off {
		return none
	}
	if name !in bundled_stdlib_names() {
		return none
	}
	return 'the ${c.profile()} profile compiles the `${short}` pack out (-d cx_no_pack_${short.replace('-',
		'_')}); the cli and platform profiles carry it'
}

// module_note is the `cx stdlib list` column for a module the composition does
// not wholly contain: `not in this build: cli profile` for a module whose pack
// is out, the missing part for a partial pack, and for a Ring-2 module in a
// build without `-d cx_platform` the natives only the platform profile composes
// — its pure surface still loads and runs there (RULED: PNAT-1: such a case is
// skipped by its `packs=platform` tag, not refused at import). '' = contained.
pub fn (c BuildComposition) module_note(name string) string {
	if _ := c.module_not_in(name) {
		return 'not in this build: cli profile'
	}
	if name.starts_with('cx-stdlib/') {
		short := name.all_after('cx-stdlib/')
		if part := module_partial_packs[short] {
			if short in c.packs_off {
				return '${part} not in this build: cli profile'
			}
		}
		return ''
	}
	if name.starts_with('cx-platform/') && !c.platform && name in bundled_stdlib_names() {
		return 'platform natives not in this build: platform profile'
	}
	return ''
}

// module_not_in_build is module_not_in over THIS artifact's composition.
pub fn module_not_in_build(name string) ?string {
	return build_composition().module_not_in(name)
}

// module_build_note is module_note over THIS artifact's composition.
pub fn module_build_note(name string) string {
	return build_composition().module_note(name)
}

// module_not_in_build_error is the import refusal for a module this build does
// not contain: the resolver matches no module IN THIS BUILD, so it is the
// unknown-registered class (CXER0213), naming the module, the pack and the
// build that carries it — refused at the `[?lib]`, where the program asked for
// it, instead of at the first call with an internal native's name.
fn module_not_in_build_error(name string, why string) IError {
	return error('MODULE_UNKNOWN_REGISTERED: module resolver `${name}` matches no module in this build: ${why} (CXER0213)')
}

// module_importer_is_bundled answers whether the module currently loading — the
// importer of the `[?lib]` being resolved — is itself a bundled module. A
// bundled module that depends on a packed-out module answers for that at its
// own composition point with its own typed code (RULED: SPF-1 — supervise
// refuses `[$supervise:start]` with CXER5095 E_SUP_NO_SCHED where `sched` is
// out), so the build refusal is the PROGRAM's import, and a user module's.
fn module_importer_is_bundled(table ModuleTable) bool {
	if table.in_flight_order.len == 0 {
		return false
	}
	return table.in_flight_order.last() in bundled_stdlib_names()
}

// ── Public entry: resolve_lib ────────────────────────────────────────────────

// resolve_lib resolves a `[?lib]` directive to a loaded `&Module`,
// recursively loading the target module if not already cached.
// Handles cycle detection and the three resolver
// shapes.
//
// Returns the resolved `&Module` on success.
//
// Errors:
//   - MODULE_CYCLE_DETECTED      : `node.resolver_source` is already
//                                  in `table.in_flight`. Surfaces as
//                                  CXER0210 at the boundary.
//   - MODULE_UNPINNED            : HTTPS-resolved module with no
//                                  cx.lock entry / no sri (CXER0211).
//   - MODULE_SRI_MISMATCH        : resolved bytes fail the pinned sri
//                                  (CXER0209; never cached).
//   - MODULE_LOCKFILE_MALFORMED  : cx.lock unparseable or unknown
//                                  schema version (CXER0212).
//   - MODULE_UNKNOWN_REGISTERED  : registered-name resolver not in
//                                  `table.registered_sources`.
//   - MODULE_FILE_NOT_FOUND      : file-path resolver could not be
//                                  read from disk under `base_dir`.
//   - any error raised by the recursive `load_module` call.
pub fn resolve_lib(node cx.LibNode, mut table ModuleTable) !&Module {
	name := node.resolver_source
	// cx-private#1813 §21 (RULED: GAPS-1): a program's (or a user module's)
	// import of a module whose natives this build compiles out refuses HERE,
	// naming the module and the build that carries it — before the cache, so
	// a bundled module having loaded it (SPF-1's own refusal point) does not
	// hand it to the program.
	if node.resolver_kind == .registered_name {
		if why := module_not_in_build(name) {
			if !module_importer_is_bundled(table) {
				return module_not_in_build_error(name, why)
			}
		}
	}
	key := module_lib_key(table, name, '')
	if key in table.modules {
		return table.modules[key] or { return error('MODULE_INTERNAL: lost cached module ${name}') }
	}
	if table.in_flight[key] {
		path := module_loader_cycle_path(table, key)
		return error('MODULE_CYCLE_DETECTED: ${path} (CXER0210)')
	}
	// rt: the text is resolved at run time — read off disk, from the module
	// cache or the network, or from the package engine; not carried by a
	// built executable nor registered in this binary. A native executable's
	// units are used only for the texts its training run resolved
	// (native_module_note, https://github.com/cx-home/cx-core-code/issues/358)
	mut rt := false
	table.https_rt = false
	source := match node.resolver_kind {
		.file_path {
			// In-memory test sources (conformance fixtures) take precedence
			// over disk: a fixture registers `'./local-helpers.cx'` keyed by
			// its literal path so the gate stays hermetic (no filesystem
			// dependency). Falls through to disk when not registered.
			if s := table.registered_sources[name] {
				s
			} else if s := module_bundled_source(key) {
				// a `cx build` executable's own module (cx-private#1951): its
				// text, carried in the payload -- no file is read
				s
			} else {
				// #1539 — reading a path-form module off DISK is a filesystem
				// read like any other, and until this it charged NOTHING: a
				// program under the empty (pure-only) set could load and run
				// `[?lib '/etc/whatever.cx']`, which is the fail-open class of
				// #713 / #1059 in its strongest form. It now charges `read`,
				// and the granted path roots judge the file through the one
				// admission function (RULED: 1061-a (5), which names `[?lib]`
				// resolution of a path-form module as an effect point).
				//
				// The in-memory registered source above stays UNGATED on
				// purpose: it touches no filesystem, and it is how the
				// conformance corpus keeps its sibling-module cases hermetic.
				// cx-private#1604: `key` is the path resolved against the
				// IMPORTING module's directory (the program file's for a
				// top-level import), never the process working directory.
				if d := cap_read_denial_message(key, "[?lib '${name}']") {
					return error('MODULE_CAP_DENIED: ${d}')
				}
				rt = true
				table.path_read[key] = true
				module_file_source(key, name)!
			}
		}
		.registered_name {
			// cx-private#1581: a platform-group module in an artifact that
			// carries no platform code (the cli / embed profile: no product
			// registered a verb family) refuses HERE, at the import, naming
			// the module and the composition — never imported fine and then
			// refused verb by verb as an undefined callable (CXER0136).
			// A built executable (cx-private#2049) is not such an artifact: it
			// carries the platform packs its closure needs (cx-private#2008),
			// so a cx-platform/ module it cannot resolve is one the building cx
			// could not either, and it refuses as that cx does, below.
			if name.starts_with('cx-platform/') && !platform_code_present() && !g_built_executable {
				return module_platform_absent_error(name)
			}
			// Phase 2.14 graft (register R3.12, RULED (b) 2026-08-09): the
			// lockfile may map a registered NAME to HTTPS-resolved bytes
			// (lockfile.md §4.2 — "resolves to an HTTPS URL … via lockfile",
			// code.md §12.1.3); that path carries the full pin + verify
			// discipline. A name with no lock entry (or a file/bundled-
			// resolved one) keeps the registry path — §4.4: sri is required
			// only for HTTPS-resolved modules.
			module_lock_load(mut table)!
			if ml := module_lock_entry(table, name) {
				if ml.resolved.starts_with('https://') {
					module_https_resolve_entry(mut table, name, ml)!
				} else {
					s := table.registered_sources[name] or {
						return module_unknown_registered_error(name, table.registered_sources)
					}
					s
				}
			} else {
				s := table.registered_sources[name] or {
					return module_unknown_registered_error(name, table.registered_sources)
				}
				s
			}
		}
		.https_url {
			// Phase 2.14 graft (register R3.12, RULED (b) 2026-08-09; spec
			// code.md §12.1.3 / lockfile.md §4.4, §5): the lockfile is the
			// AUTHORITY — an HTTPS resolver without a matching cx.lock entry
			// is unpinned remote code and refuses (CXER0211); a present
			// entry's sri is REQUIRED and verified against the resolved
			// bytes wherever they came from (the harness's in-memory
			// registry, the on-disk (url, sri) cache, or a live TLS GET).
			// Mismatched bytes are NEVER cached.
			module_https_resolve(mut table, name)!
		}
		.pkg_url {
			// distribution spec §6.2: resolve through the bound registry with
			// the full §3 verify chain; the module source is the verified
			// tree's <name>.cx code entry. In-memory test sources keyed by
			// the literal reference take precedence (hermetic fixtures).
			if s := table.registered_sources[name] {
				s
			} else if g_ring2_pkg_source.len > 0 {
				// I3: the pkg: resolver is the Ring-2 distribution
				// engine, reached through the registry slot.
				rt = true
				g_ring2_pkg_source[0](name)!
			} else {
				return error('pkg: module source requires the distribution engine (platform profile): ${name}')
			}
		}
	}
	// (read before load_module: the libraries it resolves in turn set it)
	rt = rt || table.https_rt
	mut loaded := load_module(source, key, mut table)!
	if rt {
		native_module_note(key, loaded.scope_key)
	}
	if key != name && loaded.label == '' {
		loaded.label = name
	}
	// Phase 2.15: visibility check on `:only` selective-import list.
	// When the LibNode carries `:only (a b c)`, each name MUST resolve
	// to a public symbol in the target module (either a `:scope public`
	// def or const). Private / absent names raise at load time so the
	// importer fails fast rather than at first-use.
	// The `[only …]` clause's aliased items name exports too (code.md §12.1.2).
	mut referred := []string{}
	if bare := node.only_imports {
		referred << bare
	}
	for _, export in node.only_aliases {
		if export !in referred {
			referred << export
		}
	}
	if referred.len > 0 {
		names := referred
		for sym in names {
			has_def := loaded.has_def(sym)
			has_const := sym in loaded.consts
			if !has_def && !has_const {
				return error('MODULE_SYMBOL_NOT_FOUND: `:only` requested `${sym}` from `${name}` but no `[?def]` / `[?const]` with that name is declared')
			}
			// A `scope=platform` member may be named here; whether it is
			// visible is the importer's question, answered where the
			// members register (a program never receives it).
			if has_def && !loaded.is_def_public(sym) && !loaded.is_def_platform(sym) {
				return error('MODULE_SYMBOL_NOT_PUBLIC: `:only` requested `${sym}` from `${name}` but `[?def ${sym}]` is private (default — add `:scope public` to export)')
			}
			if has_const && !loaded.is_const_public(sym) && !loaded.is_const_platform(sym) {
				return error('MODULE_SYMBOL_NOT_PUBLIC: `:only` requested `${sym}` from `${name}` but `[?const ${sym}]` is private (default — add `:scope public` to export)')
			}
		}
	}
	return loaded
}

// ── Phase 2.14: lockfile-pinned HTTPS resolution (register R3.12, RULED (b)) ──

// module_lock_load lazily loads `<module_lock_dir>/cx.lock` into the table,
// once. A harness-seeded lockfile (table.lockfile already set) wins; an absent
// file is fine (programs with no remote modules need no lockfile — the
// first HTTPS resolver will then refuse UNPINNED); a malformed file or an
// unrecognized schema version refuses loudly (lockfile.md §3.1, CXER0212).
fn module_lock_load(mut table ModuleTable) ! {
	if table.lock_probed {
		return
	}
	table.lock_probed = true
	if _ := table.lockfile {
		return
	}
	// a built executable's carried lock rows (payload_lock_key) are the pins
	// its build read: they answer, not a cx.lock where it is started
	// (https://github.com/cx-home/cx-core-code/issues/347)
	if g_carried_lock != '' {
		lf := cx.parse_lockfile_text(g_carried_lock) or {
			return error('MODULE_LOCKFILE_MALFORMED: the executable\'s carried cx.lock: ${err.msg()} (CXER0212)')
		}
		table.lockfile = lf
		return
	}
	p := os.join_path(module_lock_dir(table), 'cx.lock')
	if !os.exists(p) {
		return
	}
	lf := cx.read_lockfile(p) or {
		return error('MODULE_LOCKFILE_MALFORMED: ${p}: ${err.msg()} (CXER0212)')
	}
	if lf.schema_version != '1' {
		return error('MODULE_LOCKFILE_MALFORMED: ${p}: unrecognized cx.lock schema version `${lf.schema_version}` — this loader reads version=1 (lockfile.md §3.1, no graceful degrade) (CXER0212)')
	}
	table.lockfile = lf
}

// module_lock_dir answers the directory whose cx.lock pins a table's modules:
// the table's own base, else the directory of the program FILE the CLI runs —
// lockfile.md §2: the lockfile sits "in the same directory as the program's
// top-level `.cx` source file", which is where `cx build` reads it too
// (build_verb.v) — else the working directory (`-e` and stdin programs have
// no file). The run read `./cx.lock` of the working directory, so a program
// run from its parent refused every pinned library CXER0211
// (https://github.com/cx-home/cx-core-code/issues/357). A built executable
// keeps the working directory: the program directory it is rooted at is the
// building machine's.
fn module_lock_dir(table ModuleTable) string {
	if table.base_dir != '' {
		return table.base_dir
	}
	if g_program_dir != '' && !g_built_executable {
		return g_program_dir
	}
	return '.'
}

// module_lock_entry finds the `[module]` entry for a resolver string by
// literal name match (lockfile.md §4.1). §4.3.1's selection rule: the
// entry with NO version field wins; when every match carries a version
// (and the `[?lib]` has no hotfix override — not yet parsed into LibNode),
// there is no selectable entry and the caller refuses UNPINNED.
fn module_lock_entry(table ModuleTable, name string) ?cx.ModuleLock {
	lf := table.lockfile or { return none }
	for ml in lf.modules {
		if ml.name != name {
			continue
		}
		if _ := ml.version {
			continue
		}
		return ml
	}
	return none
}

// module_https_resolve — the direct-URL entry: pin lookup, then the shared
// entry path.
fn module_https_resolve(mut table ModuleTable, name string) !string {
	module_lock_load(mut table)!
	ml := module_lock_entry(table, name) or {
		return error('MODULE_UNPINNED: HTTPS module `${name}` has no matching cx.lock entry — remote code must be integrity-pinned (code.md §12.1.3 / lockfile.md §4.4) (CXER0211)')
	}
	return module_https_resolve_entry(mut table, name, ml)
}

// module_https_resolve_entry retrieves + verifies HTTPS-resolved bytes for
// a lock entry: sri REQUIRED (§4.4), bytes from the in-memory registry /
// the (url, sri) cache / a live TLS GET, verified byte-identically, and
// cached ONLY after verification succeeds (a poisoned fetch is never
// cached, §4.4).
fn module_https_resolve_entry(mut table ModuleTable, name string, ml cx.ModuleLock) !string {
	sri := ml.integrity or {
		return error('MODULE_UNPINNED: cx.lock entry for `${name}` carries no sri — required for HTTPS-resolved modules (lockfile.md §4.4) (CXER0211)')
	}
	verify_sri_shape(sri) or {
		return error('MODULE_SRI_MALFORMED: lockfile sri for `${name}` is malformed: ${err.msg()}')
	}
	url := if ml.resolved.starts_with('https://') { ml.resolved } else { name }
	bytes, live := module_https_bytes(mut table, url, sri)!
	ok := verify_sri(sri, bytes)!
	if !ok {
		return error('MODULE_SRI_MISMATCH: `${name}` resolved bytes do not match the cx.lock sri (CXER0209)')
	}
	if live {
		module_cache_store(url, sri, bytes)
	}
	return bytes
}

// module_https_bytes returns (bytes, fetched-live). Source precedence:
// the harness's in-memory registry (the hermetic conformance seam — the
// caller still verifies, which is exactly how the tampered fixtures
// refuse), then the on-disk (url, sri) cache, then the live transport.
fn module_https_bytes(mut table ModuleTable, url string, sri string) !(string, bool) {
	if s := table.registered_sources[url] {
		return s, false
	}
	// a built executable carries the pinned bytes of each library its cx.lock
	// maps to https (https://github.com/cx-home/cx-core-code/issues/347,
	// DESIGN-2130 rev 2): keyed by the url itself, never module_bundle_key
	// (it normalises paths); the caller verifies them against the sri
	if s := g_bundled_modules[payload_https_prefix + url] {
		return s, false
	}
	cpath := module_cache_path(url, sri)
	table.https_rt = true
	if os.exists(cpath) {
		c := os.read_file(cpath) or {
			return error('MODULE_CACHE_UNREADABLE: ${cpath}: ${err.msg()}')
		}
		return c, false
	}
	b := module_fetch_transport(url)!
	return b, true
}

// module_fetch_transport — the live GET. The http-client PACK carries the
// real transport (module_fetch_https_live, in the pack-gated sibling
// file); an engine composed without the pack refuses loudly here — the
// on-disk cache and pre-registered pinned sources stay loadable (they
// need no network).
fn module_fetch_transport(url string) !string {
	$if cx_no_pack_http_client ? {
		return error('MODULE_HTTPS_FETCH_UNAVAILABLE: this engine composition carries no http-client pack — only cached or pre-registered pinned modules are loadable (resolver=`${url}`)')
	} $else $if cx_kit ? {
		// in the link kit the transport is the http-client slot's
		// (code_slot_http_client sets the hook), so an executable whose
		// closure resolves no module over https links no client or TLS;
		// cx build links the slot whenever the closure holds such a resolver
		// (build_closure_fill, cx-private#2008)
		if isnil(g_module_fetch_https) {
			return error('MODULE_HTTPS_FETCH_UNAVAILABLE: this executable links no http client — only cached or pre-registered pinned modules are loadable (resolver=`${url}`)')
		}
		return g_module_fetch_https(url)
	} $else {
		return module_fetch_https_live(url)
	}
}

// ModuleFetchHook is the live https module transport (module_fetch_https_live).
type ModuleFetchHook = fn (url string) !string

// g_module_fetch_https is that transport in the link kit, set by the
// http-client slot's installer; nil when the slot is not linked
// (cx-private#2008).
__global g_module_fetch_https = ModuleFetchHook(unsafe { nil })

// module_cache_dir — `$CX_MODULE_CACHE` override (tests / hermetic CI),
// else the user cache dir. The key is the (url, sri) PAIR (lockfile.md
// §5): bumping the sri in cx.lock is a fresh cache miss by construction.
fn module_cache_dir() string {
	env := os.getenv('CX_MODULE_CACHE')
	if env != '' {
		return env
	}
	return os.join_path(os.cache_dir(), 'cx', 'modules')
}

fn module_cache_path(url string, sri string) string {
	key := sha256.hexhash('${url}\x00${sri}')
	return os.join_path(module_cache_dir(), '${key}.cx')
}

// module_cache_path_for_test exposes the (url, sri) cache path to the
// loader's own test battery (cache seeding under $CX_MODULE_CACHE).
pub fn module_cache_path_for_test(url string, sri string) string {
	return module_cache_path(url, sri)
}

// module_cache_store persists verified bytes. A failed write is a lost
// OPTIMIZATION only (the next resolve re-fetches and re-verifies), so it
// degrades silently by design — correctness never depends on the cache.
fn module_cache_store(url string, sri string, content string) {
	dir := module_cache_dir()
	os.mkdir_all(dir) or { return }
	os.write_file(module_cache_path(url, sri), content) or {}
}

// module_https_carry answers the bytes of an https library a cx.lock row pins
// (url, sri) for `cx build` to carry (https://github.com/cx-home/cx-core-code/issues/347):
// the (url, sri) cache, else one live GET through the loader's transport (the
// caller grants `net` for the url's host alone, as cx lock does), verified
// against the sri — bytes that do not verify are refused, never cached.
pub fn module_https_carry(url string, sri string) !string {
	verify_sri_shape(sri)!
	cpath := module_cache_path(url, sri)
	mut live := false
	mut b := ''
	if os.exists(cpath) {
		b = os.read_file(cpath) or { return error('MODULE_CACHE_UNREADABLE: ${cpath}: ${err.msg()}') }
	} else {
		b = module_fetch_transport(url)!
		live = true
	}
	if !verify_sri(sri, b)! {
		return error('MODULE_SRI_MISMATCH: `${url}` resolved bytes do not match the cx.lock sri (CXER0209)')
	}
	if live {
		module_cache_store(url, sri, b)
	}
	return b
}

// module_lock_fetch is `cx lock`'s fetch (https://github.com/cx-home/cx-core-code/issues/348):
// one live GET of an https library through the loader's own transport (TLS
// verify always on, the `net` grant checked), the sri of the bytes under
// `algo`, and those bytes kept in the (url, sri) cache, so the first run after
// the lock loads them with no network. Answers the sri.
pub fn module_lock_fetch(url string, algo string) !string {
	b := module_fetch_transport(url)!
	sri := make_sri(algo, b)!
	module_cache_store(url, sri, b)
	return sri
}

// module_lock_cached_bytes answers the bytes of a pinned https row from the
// (url, sri) cache, verified against `sri` — none when the cache holds no
// bytes for the pair or they do not verify. `cx lock` reads a library's own
// [?lib] lines through it (https://github.com/cx-home/cx-core-code/issues/357);
// a row it pins in the same run is in the cache already (module_lock_fetch).
pub fn module_lock_cached_bytes(url string, sri string) ?string {
	cpath := module_cache_path(url, sri)
	if !os.exists(cpath) {
		return none
	}
	b := os.read_file(cpath) or { return none }
	ok := verify_sri(sri, b) or { return none }
	if !ok {
		return none
	}
	return b
}

// make_sri computes the W3C SRI string for content under `algo` — the
// producer-side complement of verify_sri (same registry), used by the
// conformance seeding, tests, and `cx lock` tooling.
pub fn make_sri(algo string, content string) !string {
	digest := match algo {
		'sha256' { sha256.sum256(content.bytes())[..] }
		'sha384' { sha512.sum384(content.bytes())[..] }
		'sha512' { sha512.sum512(content.bytes())[..] }
		'blake3' { blake3.sum256(content.bytes())[..] }
		else {
			return error('MODULE_SRI_MALFORMED: unsupported algo `${algo}` (registry: sha256, sha384, sha512, blake3)')
		}
	}
	return '${algo}-${base64.encode(digest)}'
}

// ── Public entry: verify_sri ─────────────────────────────────────────────────

// verify_sri verifies an SRI integrity string per spec/03-approved/core/lockfile.md
// §4.4 against the given content bytes. Returns true on match,
// false on shape-valid mismatch (the caller decides whether to
// raise CXER0209). Malformed SRI shape raises MODULE_SRI_MALFORMED.
//
// The SRI string MUST have the W3C form `<algo>-<base64>` with
// `algo` ∈ {`sha384`, `sha512`}. The base64 segment MUST decode to
// the expected digest length for the algorithm (48 bytes for
// sha384; 64 bytes for sha512).
pub fn verify_sri(integrity string, content string) !bool {
	parsed := verify_sri_shape(integrity)!
	// I1 stream 19 (L35): the SRI algo set is UNIFIED with the stdlib lane
	// against the one registry — sha256/sha384/sha512/blake3 (W3C dash
	// spelling; the divergence had the loader rejecting what the stdlib
	// accepted).
	computed_digest := match parsed.algo {
		'sha256' { sha256.sum256(content.bytes()) }
		'sha384' { sha512.sum384(content.bytes()) }
		'sha512' {
			d := sha512.sum512(content.bytes())
			d
		}
		'blake3' { blake3.sum256(content.bytes()) }
		else {
			return error('MODULE_SRI_MALFORMED: unsupported algo `${parsed.algo}` (registry: sha256, sha384, sha512, blake3)')
		}
	}
	if computed_digest.len != parsed.expected_digest.len {
		return false
	}
	for i, b in computed_digest {
		if b != parsed.expected_digest[i] {
			return false
		}
	}
	return true
}

// SriShape is the parsed shape of an SRI integrity string — the
// algo identifier plus the decoded binary digest bytes.
pub struct SriShape {
pub:
	algo            string
	expected_digest []u8
}

// verify_sri_shape parses an SRI integrity string and validates its
// structural shape (algo prefix + dash + base64 segment with correct
// decoded length). Does NOT compare against any content — that's
// the job of `verify_sri`. Used by `resolve_lib` to validate SRI
// shape pre-fetch even when the bytes are not yet available.
pub fn verify_sri_shape(integrity string) !SriShape {
	if integrity.len == 0 {
		return error('MODULE_SRI_MALFORMED: empty integrity string')
	}
	dash := integrity.index('-') or {
		return error('MODULE_SRI_MALFORMED: missing `-` separator in `${integrity}`')
	}
	if dash == 0 {
		return error('MODULE_SRI_MALFORMED: empty algo in `${integrity}`')
	}
	algo := integrity[..dash]
	b64 := integrity[dash + 1..]
	if b64.len == 0 {
		return error('MODULE_SRI_MALFORMED: empty base64 segment in `${integrity}`')
	}
	expected_len := match algo {
		'sha256' { 32 }
		'sha384' { 48 }
		'sha512' { 64 }
		'blake3' { 32 }
		else {
			return error('MODULE_SRI_MALFORMED: unsupported algo `${algo}` (registry: sha256, sha384, sha512, blake3)')
		}
	}
	decoded := base64.decode(b64)
	if decoded.len != expected_len {
		return error('MODULE_SRI_MALFORMED: ${algo} digest must decode to ${expected_len} bytes, got ${decoded.len}')
	}
	return SriShape{
		algo:            algo
		expected_digest: decoded
	}
}

// ── Internals: directive scanner ─────────────────────────────────────────────

// ModuleLoaderDirectiveKind discriminates the three top-level
// directive shapes the loader walks at Pass 1.
pub enum ModuleLoaderDirectiveKind {
	lib
	def
	const_
}

pub struct ModuleLoaderDirective {
pub:
	kind ModuleLoaderDirectiveKind
	text string
	// start is the byte offset of the span's opening `[` in the module
	// source (ModuleLoaderSpan.start): a heads-only def keeps it, so its
	// lazy body parse counts its position from there (cx-private#1934)
	start int
}

// ModuleLoaderSpanKind discriminates EVERY top-level bracket span the
// scanner walks: the three loader directives, any other `[?…]`
// directive (e.g. `[?cx …]`), and plain (non-directive) elements —
// the module's co-located doc blocks ([module-doc]/[fn-doc]) among
// them. Stream 18: `cx:ast` serves the plain spans as its `docs`
// array (verbatim source — each span parses cleanly as DATA on its
// own, where a whole-module data parse chokes on program-bearing
// def bodies).
pub enum ModuleLoaderSpanKind {
	lib
	def
	const_
	other_directive
	plain
}

pub struct ModuleLoaderSpan {
pub:
	kind ModuleLoaderSpanKind
	text string
	// start is the byte offset of the span's opening `[` in the module
	// source — the position a refusal inside the span counts from
	// (cx-private#1777).
	start int
}

// module_loader_scan_directives walks the module source string and
// returns the list of top-level `[?lib …]` / `[?def …]` /
// `[?const …]` directive forms in source order. Skips comments
// (`[; … ]`) and whitespace between directives. Other top-level
// content is permitted and silently ignored at Phase 2.13 partial
// (a future hardening pass will raise on stray text).
//
// The scanner is bracket-counting: it tracks `[` / `]` nesting and
// returns the verbatim outer-bracket span for each recognised
// directive. The directive head is matched by literal-prefix
// comparison against `[?lib`, `[?def`, `[?const`. (Layered over
// module_loader_scan_spans — ONE scanner, two views.)
pub fn module_loader_scan_directives(source string) ![]ModuleLoaderDirective {
	spans := module_loader_scan_spans(source)!
	mut out := []ModuleLoaderDirective{}
	for sp in spans {
		k := match sp.kind {
			.lib { ModuleLoaderDirectiveKind.lib }
			.def { ModuleLoaderDirectiveKind.def }
			.const_ { ModuleLoaderDirectiveKind.const_ }
			else { continue }
		}
		out << ModuleLoaderDirective{
			kind:  k
			text:  sp.text
			start: sp.start
		}
	}
	return out
}

// module_loader_scan_spans is the kinds-preserving scan: every
// top-level bracket span in source order, classified. Same skipping
// rules (whitespace, `#` line comments, `[; … ]` block comments,
// `[# … #]` raw blocks) and the same stray-`]` refusal.
// module_loader_line_col answers the 1-based line and column of byte `at`.
fn module_loader_line_col(src []u8, at int) (int, int) {
	mut line := 1
	mut col := 1
	for k := 0; k < at && k < src.len; k++ {
		if src[k] == `\n` {
			line++
			col = 1
		} else {
			col++
		}
	}
	return line, col
}

// module_loader_view answers `n` bytes of `source` from `at` as a string that
// shares them (cx-private#1977). It is marked literal, so no string free ever
// releases it: a free through a view would release the whole source it points
// into.
@[inline]
fn module_loader_view(source string, at int, n int) string {
	return unsafe {
		string{
			str:    source.str + at
			len:    n
			is_lit: 1
		}
	}
}

pub fn module_loader_scan_spans(source string) ![]ModuleLoaderSpan {
	mut out := []ModuleLoaderSpan{}
	// cx-private#1977: the scan reads the source's own bytes and every span is
	// a view into them (module_loader_view) — a module load copied its source
	// once whole and then once more span by span (json-codec's five [?lib]s:
	// 0.30 MB of the loads' 3.3 MB). A view keeps the source alive (the
	// collector follows an interior pointer), and the Module keeps it anyway.
	src := unsafe { source.str.vbytes(source.len) }
	mut i := 0
	for i < src.len {
		c := src[i]
		// Skip whitespace.
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			i++
			continue
		}
		// Skip CX `#` line comments to end-of-line (#20): a commented-out
		// `[?lib]` / `[?def]` / `[?const]` must NOT be scanned as a real
		// directive on import, exactly as the direct-run lexer ignores it. At
		// the scanner's top level a `#` always begins a line comment (directives
		// are `[…]`, raw `[# … #]` blocks are skipped as a balanced span below).
		if c == `#` {
			for i < src.len && src[i] != `\n` {
				i++
			}
			continue
		}
		// Skip CX `[; … ]` block comments (the current comment form, depth-aware
		// over nested `[`…`]`). The body is OPAQUE prose, so — unlike a directive
		// span — it is NOT quote-shielded: an apostrophe in the prose (e.g.
		// "draft's") must not open a string span and swallow the closing `]`.
		// Mirrors the data reader's read_until_close (parser.v). Without this a
		// `[; … ]` comment fell through to find_close_bracket and mis-balanced.
		if i + 1 < src.len && c == `[` && src[i + 1] == `;` {
			open_at := i
			mut depth := 1
			i += 2
			for i < src.len && depth > 0 {
				if src[i] == `[` {
					depth++
				} else if src[i] == `]` {
					depth--
				}
				i++
			}
			if depth > 0 {
				// cx-private#1821 §6 (RULED: GAPS-2): a block comment that never
				// closes swallowed the rest of the module, which then loaded
				// EMPTY with no word (every call E_NO_CALLABLE) while a direct
				// run of the same file refused "unterminated block comment". The
				// loader refuses it too, naming the line the comment opened on.
				line, col := module_loader_line_col(src, open_at)
				return error('MODULE_PARSE: unterminated block comment `[;` opened at line ${line}:${col} runs to the end of the module (a `[` inside the comment — an interval such as `[0, 360)` — opens a nested level that never closes; write the comment\'s brackets balanced or use a `#` line comment)')
			}
			continue
		}
		// A top-level `[# … #]` raw-text block (#1661, RULED: SHIP-1): the
		// module's own prose, VERBATIM — no nesting, no quotes, no comments, so a
		// `[?def` spelled in it declares nothing. It has to be recognised HERE,
		// before the `#` line-comment arm and the bracket balancer: the balancer
		// treats a raw span as opaque only INSIDE a form, so at position 0 it
		// counted the `[`, read the `#` after it as a line comment and swallowed
		// the block's closing `#]` — "unbalanced `[` starting at position 0" for
		// a file the program reader runs. It is a `.plain` span, the kind every
		// other top-level non-directive form (a co-located doc block) is.
		if cx.raw_span_open_at(src, i) {
			end := cx.raw_span_end(src, i) or {
				return error('MODULE_PARSE: unterminated `[#…#]` raw text starting at position ${i}')
			}
			out << ModuleLoaderSpan{
				kind:  .plain
				text:  module_loader_view(source, i, end - i)
				start: i
			}
			i = end
			continue
		}
		if c == `]` {
			// A stray top-level `]` has no matching `[` — the module is
			// structurally malformed (grammar GR-STRAY-CLOSE; BareValue [L70]
			// excludes `]`, so it can never be prose either). Fail LOUDLY at
			// load: `cx fmt` and direct eval already reject this shape, and
			// silently skipping it here made the loader serve modules the
			// other entry points refuse (#289 — the xap-marine composer.cx
			// stray closer loaded and ran for weeks).
			return error('MODULE_PARSE: stray top-level `]` with no matching `[` at byte ${i} (GR-STRAY-CLOSE)')
		}
		if c != `[` {
			// Stray non-directive token at top level — skip ahead to
			// the next `[` to remain forward-tolerant. Future
			// hardening pass MAY raise.
			i++
			continue
		}
		// Classify the span by head prefix.
		mut kind := ModuleLoaderSpanKind.plain
		if i + 1 < src.len && src[i + 1] == `?` {
			kind = .other_directive
			if module_loader_starts_with(src, i, '[?lib') {
				// Disambiguate `[?lib` vs `[?libx`: require space or `]` after.
				next := if i + 5 < src.len { src[i + 5] } else { u8(0) }
				if next == ` ` || next == `\t` || next == `\n` || next == `\r` || next == `]` {
					kind = .lib
				}
			}
			if kind == .other_directive && module_loader_starts_with(src, i, '[?def') {
				next := if i + 5 < src.len { src[i + 5] } else { u8(0) }
				if next == ` ` || next == `\t` || next == `\n` || next == `\r` || next == `]` {
					kind = .def
				}
			}
			if kind == .other_directive && module_loader_starts_with(src, i, '[?const') {
				next := if i + 7 < src.len { src[i + 7] } else { u8(0) }
				if next == ` ` || next == `\t` || next == `\n` || next == `\r` || next == `]` {
					kind = .const_
				}
			}
		}
		// Locate end of bracket-balanced span (with quote-shielding).
		end := module_loader_find_close_bracket(src, i)!
		out << ModuleLoaderSpan{
			kind:  kind
			text:  module_loader_view(source, i, end + 1 - i)
			start: i
		}
		i = end + 1
	}
	return out
}

fn module_loader_starts_with(src []u8, pos int, lit string) bool {
	lb := lit.bytes()
	if pos + lb.len > src.len {
		return false
	}
	for j, b in lb {
		if src[pos + j] != b {
			return false
		}
	}
	return true
}

// module_loader_find_close_bracket returns the byte index of the
// `]` that closes the bracket opened at `start`. Handles nested
// brackets and shields against `[` / `]` appearing inside single-
// or double-quoted string literals. `#` line comments, `[; … ]`
// block comments, and `[#…#]` raw text inside the span are OPAQUE
// (#289): an apostrophe in a comment (`no-op'd`) must not open a
// string span and swallow the rest of the module — the shared
// recognizers in cx/lexical.v keep this scan byte-identical to the
// program lexer's skipping.
fn module_loader_find_close_bracket(src []u8, start int) !int {
	if start >= src.len || src[start] != `[` {
		return error('MODULE_PARSE: scanner asked to balance non-`[` byte at position ${start}')
	}
	mut depth := 0
	mut i := start
	mut in_str := u8(0)
	mut template := false
	for i < src.len {
		b := src[i]
		if in_str != 0 {
			if b == `\\` && i + 1 < src.len {
				i += 2
				continue
			}
			if template && b == `{` {
				// a `[?str` template's hole (RULED: 1261-a): to its matching
				// `}`, quoted strings inside it skipped, so the hole may carry
				// the template's own quote; `{{` is a literal brace pair
				if i + 1 < src.len && src[i + 1] == `{` {
					i += 2
					continue
				}
				end := cx.str_hole_end(src, i) or {
					return error('MODULE_PARSE: unbalanced `[` starting at position ${start}')
				}
				i = end + 1
				continue
			}
			if b == in_str {
				in_str = 0
			}
			i++
			continue
		}
		if cx.hash_line_comment_at(src, i) {
			i = cx.line_comment_end(src, i)
			continue
		}
		if i > start && cx.block_comment_open_at(src, i) {
			i = cx.block_comment_end(src, i) or {
				return error('MODULE_PARSE: unterminated `[; … ]` comment inside form starting at position ${start}')
			}
			continue
		}
		if i > start && cx.raw_span_open_at(src, i) {
			i = cx.raw_span_end(src, i) or {
				return error('MODULE_PARSE: unterminated `[#…#]` raw text inside form starting at position ${start}')
			}
			continue
		}
		// Triple-quoted string `"""…"""` / `'''…'''` / `r'''…'''` — skip its whole
		// span. Raw (no escapes), so a `[`/`]` (or a `[?def`-looking token)
		// inside a co-located doc example or a regex is NOT counted toward
		// bracket balance (cx-core-code#478).
		if tq_end := module_loader_triple_end(src, i, start) {
			i = tq_end
			continue
		}
		// a quote opens a string only at a token start (RULED: 1521-a, the
		// program lexer's rule): glued to a word or a backtick run (`row's`,
		// `filter`'s) it is a prose apostrophe, and reading it as an opener
		// swallowed the form's closing `]` (cx-private#2049: `cx build` refused
		// programs `cx` runs); an `r` prefix at a token start (`r'\['`) leaves
		// its quote an opener (cx-core-code#478)
		if q := module_loader_quote_open_at(src, i, start) {
			in_str = src[q]
			template = module_loader_str_template_at(src, q)
			i = q + 1
			continue
		}
		if b == `[` {
			depth++
		} else if b == `]` {
			depth--
			if depth == 0 {
				return i
			}
		}
		i++
	}
	return error('MODULE_PARSE: unbalanced `[` starting at position ${start}')
}

// module_loader_triple_end: the index one past the triple-quoted literal that
// opens at I (`"""…"""`, `'''…'''`, or the raw `r'''…'''` / `r"""…"""`), by the
// program lexer's own opener and close rules (cx.triple_quote_prefix_len /
// cx.scan_triple_quoted_opt, lookahead-on-close included); none when no triple
// opens there. A `'''` or `r'''` opens one only at a token start, so its third
// quote is never read as a prose apostrophe (cx-core-code#478: a [?lib] module
// holding `'''a]b'''` was refused MODULE_PARSE); `"""` opens one anywhere, as it
// always has here. An unterminated one runs to the end of the source.
fn module_loader_triple_end(src []u8, i int, span_start int) ?int {
	b := src[i]
	if b != `'` && b != `"` && b != `r` {
		return none
	}
	prefix := cx.triple_quote_prefix_len(src, i)
	if prefix < 0 || (b != `"` && !cx.span_token_start_at(src, i, span_start)) {
		return none
	}
	_, n := cx.scan_triple_quoted_opt(src, i + prefix, src[i + prefix], true) or {
		return src.len
	}
	return i + prefix + n
}

// module_loader_quote_open_at: the index of the quote that opens a one-quote
// string at I — I itself for a `'` / `"` at a token start, I + 1 for an `r`
// prefix at a token start (`r'a]b'`, `r'\['`: the quote after the prefix is
// no prose apostrophe, cx-core-code#478) — or none
fn module_loader_quote_open_at(src []u8, i int, span_start int) ?int {
	b := src[i]
	if b == `'` || b == `"` {
		if cx.span_token_start_at(src, i, span_start) {
			return i
		}
		return none
	}
	if b == `r` && i + 1 < src.len && (src[i + 1] == `'` || src[i + 1] == `"`)
		&& cx.span_token_start_at(src, i, span_start) {
		return i + 1
	}
	return none
}

// module_loader_str_template_at: the quote at Q opens the string literal that
// follows a `[?str` head (whitespace between), a template whose holes the
// program lexer reads to their matching `}` (RULED: 1261-a)
fn module_loader_str_template_at(src []u8, q int) bool {
	mut j := q - 1
	for j >= 0 && cx.is_ws(src[j]) {
		j--
	}
	return j >= 4 && j < q - 1 && module_loader_starts_with(src, j - 4, '[?str')
}

// ── Internals: const toposort ────────────────────────────────────────────────

// module_loader_toposort_consts builds the reference graph over the
// `[?const]` declarations and returns a topological ordering per
//
// Edge construction: scan each const's value_source for bareword
// tokens; for every token that matches another const's name,
// record an edge `current → other`. This is a conservative
// over-approximation (it can pick up name collisions with locally-
// scoped barewords) but is sufficient at Phase 2.13 partial for
// the dependency-order contract — full cx.ProgramExpr scope-aware
// reference extraction is the Phase 2.x graft.
//
// Topological sort: Kahn's algorithm. Stable wrt source order when
// no dependency edges constrain the result.
//
// Errors:
//   - "MODULE_CONST_CYCLE: ..."  : the const reference graph contains
//                                  a cycle. Surfaces as CXER0214 at
// the boundary.
fn module_loader_toposort_consts(consts map[string]cx.ConstNode, defs map[string]cx.DefNode, heads map[string]&DefHead) ![]string {
	mut names := []string{}
	for k, _ in consts {
		names << k
	}
	// Edges: name → list-of-deps (names referenced by name's body, and —
	// gap-146, cx-private#1809, RULED: GAPS-1 — the consts read by every
	// [?def] the body calls, transitively through the defs those call: a def
	// called from a const body reads the module's consts, so they must be
	// evaluated first).
	mut deps := map[string][]string{}
	for k, c in consts {
		mut my_deps := []string{}
		mut seen_defs := map[string]bool{}
		module_loader_const_deps(k, module_loader_extract_barewords(c.value_source), []string{},
			consts, defs, heads, mut seen_defs, mut my_deps)
		deps[k] = my_deps
	}
	// In-degree count.
	mut indeg := map[string]int{}
	for n in names {
		indeg[n] = 0
	}
	for n in names {
		for d in deps[n] {
			indeg[d] = (indeg[d] or { 0 }) + 1
		}
	}
	// Kahn: repeatedly emit nodes with zero in-degree.
	mut out := []string{}
	mut ready := []string{}
	for n in names {
		if (indeg[n] or { 0 }) == 0 {
			ready << n
		}
	}
	for ready.len > 0 {
		// Pop deterministically (use source-order stability by
		// scanning the ready list for the lexicographically smallest
		// — guarantees test determinism without an explicit source-
		// order index).
		mut best := 0
		for j in 1 .. ready.len {
			if ready[j] < ready[best] {
				best = j
			}
		}
		n := ready[best]
		ready.delete(best)
		out << n
		for d in deps[n] {
			indeg[d] = (indeg[d] or { 0 }) - 1
			if indeg[d] == 0 {
				ready << d
			}
		}
	}
	if out.len != names.len {
		// At least one cycle remains.
		mut stuck := []string{}
		for n in names {
			if (indeg[n] or { 0 }) > 0 {
				stuck << n
			}
		}
		return error('MODULE_CONST_CYCLE: cyclic [?const] dependency among ${stuck.join(" → ")} (CXER0214)')
	}
	// Reverse: Kahn's algorithm as written emits roots first (consts
	// with no inbound edges). For evaluation order we want
	// dependencies-first — so emit in reverse: leaves first.
	mut rev := []string{cap: out.len}
	for j := out.len - 1; j >= 0; j-- {
		rev << out[j]
	}
	return rev
}

// module_loader_extract_barewords returns the list of bareword
// tokens (`[A-Za-z_][A-Za-z0-9_?!-]*`) in the given source string.
// Quote-shielded: tokens inside `'…'` / `"…"` are NOT extracted.
// Used by toposort to identify const-to-const reference edges.
fn module_loader_extract_barewords(src string) []string {
	mut out := []string{}
	bytes := src.bytes()
	mut i := 0
	mut in_str := u8(0)
	for i < bytes.len {
		b := bytes[i]
		if in_str != 0 {
			if b == `\\` && i + 1 < bytes.len {
				i += 2
				continue
			}
			if b == in_str {
				in_str = 0
			}
			i++
			continue
		}
		if b == `'` || b == `"` {
			in_str = b
			i++
			continue
		}
		if module_loader_is_name_start(b) {
			start := i
			i++
			for i < bytes.len && module_loader_is_name_cont(bytes[i]) {
				i++
			}
			out << bytes[start..i].bytestr()
			continue
		}
		i++
	}
	return out
}

@[inline]
fn module_loader_is_name_start(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || b == `_`
}

@[inline]
fn module_loader_is_name_cont(b u8) bool {
	return module_loader_is_name_start(b) || (b >= `0` && b <= `9`) || b == `-` || b == `?`
		|| b == `!`
}

// ── Internals: file I/O ──────────────────────────────────────────────────────

// module_scan_named, module_parse_lib, module_file_source and
// module_lib_resolve_failed are the load's own refusals of a module's text, of
// one of its [?lib] forms, of a path-form module's file and of a [?lib] inside
// a module that did not resolve: `cx build`'s closure check (vcx/cmd
// build_lib_check.v) reads the same three, so a program the run refuses at a
// [?lib] the build refuses with the run's sentence (cx-private#2049).
// module_scan_named: a scan refusal names the module it is about (#1821 §6).
pub fn module_scan_named(source string, name string) ![]ModuleLoaderDirective {
	directives := module_loader_scan_directives(source) or {
		return error('${err.msg()} — in module `${name}`')
	}
	return directives
}

pub fn module_parse_lib(name string, text string) !cx.LibNode {
	n := cx.parse_lib(text) or {
		return error('MODULE_PARSE: [?lib] parse failed in module `${name}`: ${err}')
	}
	return n
}

// module_lib_resolve_failed is the load's message for a [?lib] of module
// `name` that did not resolve: the inner failure with the module named.
pub fn module_lib_resolve_failed(name string, msg string) string {
	return 'MODULE_LIB_RESOLVE_FAILED: in module `${name}`: ${msg}'
}

// module_file_source reads a path-form module's file at `key` (the path
// resolved against the importing module's directory) for the resolver `name`.
pub fn module_file_source(key string, name string) !string {
	s := module_loader_read_file(key, '') or {
		return error('MODULE_FILE_NOT_FOUND: `${name}` not readable: ${err}')
	}
	return s
}

// module_loader_read_file resolves a file-path resolver under
// `base_dir`. Absolute paths (leading `/`) are read as-is;
// relative paths (`./…` / `../…`) are joined to `base_dir`. Empty
// `base_dir` falls back to the default module root
// (module_set_default_root), and with none set to the V process's CWD.
fn module_loader_read_file(path string, base_dir string) !string {
	full := module_loader_full_path(path, base_dir)
	if !os.exists(full) {
		return error('file `${full}` does not exist')
	}
	return os.read_file(full)
}

// module_loader_full_path is the resolution `module_loader_read_file` performs,
// extracted so the capability gate judges the SAME path the read opens.
fn module_loader_full_path(path string, base_dir string) string {
	if path.starts_with('/') {
		return path
	}
	if base_dir != '' {
		return os.join_path(base_dir, path)
	}
	if g_module_default_root == '' {
		return path
	}
	// The corpus file's directory first; a path that names no file there and
	// does name one under the working directory reads that one — the suites
	// written before the default root existed root their modules at their
	// repository and are run from it (cx-platform-connector's sync.cxd reaches
	// `./reference/connectors/…` so). Absent in both, the corpus-rooted path
	// is the one the refusal names (corpus-verb-module-root-002).
	rooted := os.join_path(g_module_default_root, path)
	if !os.exists(rooted) && os.exists(path) {
		return path
	}
	return rooted
}

// ── The default module root (cx-private#1813 §12; RULED: GAPS-1) ────────────
//
// A table with no `base_dir` resolved a relative file-path resolver against the
// PROCESS's working directory, so `cx corpus exercises/two-fer/two-fer.cxd`
// failed every case importing `./two-fer.cx` — the module sitting beside the
// corpus file — unless the grader was started in that directory
// (cx-home/cx-examples#6). A grader whose cases each build their own env (and
// so their own table) names the directory those cases are rooted at here, once,
// before it grades: `cx corpus` sets the corpus file's directory for the
// file's cases and clears it after. A table's own `base_dir` still wins; an
// absolute path and a registered name never consult either; '' keeps the
// working directory, which is what every other caller has always had.
__global (
	g_module_default_root string
)

// module_set_default_root names the directory a relative `[?lib './x.cx']`
// resolves against for every table with no `base_dir` ('' = the working
// directory). Set before a grading pass, never during one.
pub fn module_set_default_root(dir string) {
	g_module_default_root = dir
}

// module_default_root is the directory module_set_default_root named, or ''.
pub fn module_default_root() string {
	return g_module_default_root
}

// ── Internals: cycle path formatter ──────────────────────────────────────────

// module_loader_cycle_path builds the human-readable cycle path
// `A → B → C → A` for the MODULE_CYCLE_DETECTED error message.
// The current `in_flight_order` is the load-stack at the point of
// detection; `name` is the just-attempted re-entry that closes the
// cycle.
fn module_loader_cycle_path(table ModuleTable, name string) string {
	mut parts := []string{}
	mut started := false
	for n in table.in_flight_order {
		if n == name {
			started = true
		}
		if started {
			parts << n
		}
	}
	if parts.len == 0 {
		// Fallback — cycle root not in current stack (shouldn't
		// happen but stay defensive).
		parts << name
	}
	parts << name
	return parts.join(' → ')
}

// ── Hidden-fix: silence unused-import warning if sha256 not used ─────────────

// Reference sha256 so the import survives a future hashing-API
// change. The crypto.sha256 import is currently load-bearing for
// disjoint-domain hashing across the AST layer; we don't compute
// SHA-256 here but keep the import paired with sha512 for symmetry
// with the future hash-suite expansion.
const _module_loader_sha256_guard = sha256.sum256('cx.module-loader'.bytes()).hex()

// module_loader_const_deps collects the consts const `k` depends on from a
// token list: each token naming another const, and — gap-146 (cx-private#1809,
// RULED: GAPS-1) — the consts read by each def a token names, expanded through
// that def's body (its own parameter names excluded, so a parameter that
// shares a const's name adds no edge), each def once.
fn module_loader_const_deps(k string, tokens []string, shadowed []string, consts map[string]cx.ConstNode,
	defs map[string]cx.DefNode, heads map[string]&DefHead, mut seen_defs map[string]bool, mut out []string) {
	for tok in tokens {
		if tok == k || tok in shadowed {
			continue
		}
		if tok in consts {
			if tok !in out {
				out << tok
			}
			continue
		}
		if tok !in defs && tok !in heads {
			continue
		}
		if seen_defs[tok] {
			continue
		}
		seen_defs[tok] = true
		// a heads-only module's def is parsed again here, only when a const
		// body reaches it (cx-private#1977)
		d := defs[tok] or {
			h := heads[tok] or { continue }
			cx.parse_def(h.source) or { continue }
		}
		mut params := []string{cap: d.params.len}
		for p in d.params {
			params << p.name
		}
		module_loader_const_deps(k, module_loader_extract_barewords(d.body), params, consts, defs,
			heads, mut seen_defs, mut out)
	}
}

// g_ring1_registry_size is the registries' size once code's own init() has
// registered Ring 1's packs (bus, xsp, did, vc, authz …) — taken before any
// product's init() runs.
__global g_ring1_registry_size = 0

// ring_registry_size totals every registry a product's init() fills.
fn ring_registry_size() int {
	return g_ring2_builtins.len + g_ring2_env_main.len + g_ring2_env_shared.len +
		g_stdlib_builtin_families.len + g_ring2_directives.len + g_ring2_pkg_source.len +
		g_ring2_client_call.len + g_ring2_wait_for_service.len
}

// platform_code_present answers whether any platform product registered into
// this artifact beyond what Ring 1 registers itself — the platform group's
// code is linked (the platform profile, libcx). The cli and embed profiles
// link no product, so the registries hold Ring 1's entries only
// (cx-private#1581).
fn platform_code_present() bool {
	return ring_registry_size() > g_ring1_registry_size
}

// ── a `cx build` executable's bundled modules (cx-private#1951) ─────────────
//
// `cx build` carries the program's path-form [?lib] closure in its payload:
// each module's text keyed by its path relative to the program file's
// directory ('helper.cx', 'lib/x.cx', '../shared.cx'), an absolute resolver by
// its own path. The built executable runs its program with the program
// directory set to module_bundle_root, a directory that exists nowhere, deep
// enough that up to eight `../` steps stay inside it. A resolved path under
// it is turned back into the relative key, and the bundled text is read
// before the file system: OUT is one executable wherever it sits.

pub const module_bundle_root = '/__cx_build__/p/p/p/p/p/p/p/p'

__global g_bundled_modules = map[string]string{}

// payload_https_prefix keys the pinned bytes of a library the build's cx.lock
// maps to https, by its url; payload_lock_key carries that cx.lock's text
// (https://github.com/cx-home/cx-core-code/issues/347, DESIGN-2130 rev 2).
// Both start with NUL: no module path, and no carried module the heads image
// or the kept-def index reads.
pub const payload_https_prefix = '\x00https:'
pub const payload_lock_key = '\x00cx.lock'

// g_carried_lock: a built executable's carried cx.lock text (set_bundled_modules)
__global g_carried_lock = ''

// g_bundle_root is the directory a built executable roots its carried modules
// at: the program file's directory the build read them from
// (payload_program_dir_key, cx-private#2049), so a module is named by the path
// cx names it by — a refusal naming module_bundle_root's
// `/__cx_build__/p/…/m.cx` where cx names `/home/me/prog/m.cx` was the
// conformance corpus's six DIFF-STDERRs under the native tier — and
// module_bundle_root when the payload names none. g_bundle_rooted: the program
// is rooted there (set_program_dir keeps it).
__global g_bundle_root = module_bundle_root
__global g_bundle_rooted = false

// g_built_executable: this process is a `cx build` executable running its
// payload (the CLI sets it, set_built_executable, before evaluation)
__global g_built_executable = false

// set_built_executable records that this process runs a `cx build` payload
pub fn set_built_executable() {
	g_built_executable = true
}

// set_bundled_modules installs a built executable's modules (the CLI calls it
// once, before evaluation) and, when it carries a path-form module, roots its
// program at module_bundle_root; bundled modules alone (`bundled:<name>`,
// cx-private#2008) leave the program where it was
pub fn set_bundled_modules(m map[string]string) {
	mut mods := m.clone()
	// each carried module's heads image (module_image.v, cx-private#2051)
	// travels in the same section and is no module
	mut imgs := map[string]string{}
	for k, v in m {
		if k.starts_with(module_image_prefix) {
			imgs[k[module_image_prefix.len..]] = v
			mods.delete(k)
		}
	}
	g_bundled_module_images = imgs.move()
	// a --native build's carried const values (const_fold.v,
	// cx-home/cx-core-code#268) travel in the same section and are no module
	if cc := mods[payload_consts_key] {
		set_carried_consts(cc)
		mods.delete(payload_consts_key)
	}
	// a --native build's carried purity rows (purity_carry.v,
	// cx-home/cx-core-code#268) travel in the same section and are no module
	if pr := mods[payload_purity_key] {
		set_carried_purity(pr)
		mods.delete(payload_purity_key)
	}
	g_module_carried_digest_off = os.getenv('CX_MODULE_CARRIED_DIGEST') == '0'
	g_heads_kept_off = os.getenv('CX_HEADS_KEPT') == '0'
	// the natives the program calls (payload_natives_key, cx-private#2049)
	// travel in the same section and are no module
	if names := mods[payload_natives_key] {
		g_payload_native_names = names.split('\n').filter(it != '')
		mods.delete(payload_natives_key)
	}
	// the defs each carried module registers (module_keep.v, cx-private#2052)
	if kt := mods[payload_keep_key] {
		module_keep_set(module_keep_decode(kt))
		mods.delete(payload_keep_key)
	}
	// the consts nothing reads (const_unread.v, cx-home/cx-core-code#268)
	if ut := mods[payload_unread_consts_key] {
		const_unread_set(module_keep_decode(ut))
		mods.delete(payload_unread_consts_key)
	}
	// the kept defs' texts (module_keep.v, cx-home/cx-core-code#268)
	if dt := mods[payload_def_texts_key] {
		module_def_texts_set(dt)
		mods.delete(payload_def_texts_key)
	}
	// the build's cx.lock, carried with the https libraries it pins
	// (https://github.com/cx-home/cx-core-code/issues/347)
	g_carried_lock = mods[payload_lock_key] or { '' }
	mods.delete(payload_lock_key)
	g_bundle_root = module_bundle_root
	if pd := mods[payload_program_dir_key] {
		if os.is_abs_path(pd) {
			g_bundle_root = os.norm_path(pd)
		}
		mods.delete(payload_program_dir_key)
	}
	g_bundle_rooted = mods.keys().any(!it.starts_with('bundled:') && !it.starts_with('\x00'))
	if g_bundle_rooted {
		g_program_dir = g_bundle_root
	}
	g_bundled_modules = mods.move()
}

// module_lib_forms answers the text of every `[?lib …]` form in `src`, at
// any depth, in source order: a [?lib] inside a def body loads when the def
// runs, so `cx build` carries the bundled module it names too
// (cx-private#2049). Only a form in code counts: one inside a string (a
// fn-doc example's `"""…"""`), a `#` / `[; … ]` comment or a `[#…#]` raw span
// is text the program never loads, and counting it put cx-stdlib/bytes in
// the closure of every program importing cx-stdlib/io
// (cx-core-code#267). The skipping rules are module_loader_find_close_bracket's.
// A form the scan cannot balance is left out.
pub fn module_lib_forms(src string) []string {
	mut out := []string{}
	b := src.bytes()
	mut i := 0
	mut in_str := u8(0)
	mut template := false
	for i < b.len {
		c := b[i]
		if in_str != 0 {
			if c == `\\` && i + 1 < b.len {
				i += 2
				continue
			}
			if template && c == `{` {
				if i + 1 < b.len && b[i + 1] == `{` {
					i += 2
					continue
				}
				end := cx.str_hole_end(b, i) or { break }
				i = end + 1
				continue
			}
			if c == in_str {
				in_str = 0
			}
			i++
			continue
		}
		if cx.hash_line_comment_at(b, i) {
			i = cx.line_comment_end(b, i)
			continue
		}
		if cx.block_comment_open_at(b, i) {
			i = cx.block_comment_end(b, i) or { break }
			continue
		}
		if cx.raw_span_open_at(b, i) {
			i = cx.raw_span_end(b, i) or { break }
			continue
		}
		if tq_end := module_loader_triple_end(b, i, 0) {
			i = tq_end
			continue
		}
		if q := module_loader_quote_open_at(b, i, 0) {
			in_str = b[q]
			template = module_loader_str_template_at(b, q)
			i = q + 1
			continue
		}
		if c == `[` && module_loader_starts_with(b, i, '[?lib') {
			k := i + 5
			if k >= b.len || b[k] == `]` || b[k].is_space() {
				if end := module_loader_find_close_bracket(b, i) {
					out << src[i..end + 1]
					i = end + 1
					continue
				}
			}
		}
		i++
	}
	return out
}

// module_bundle_key is the bundle's key of a resolved module path: relative
// to module_bundle_root when under its top, else the path itself
pub fn module_bundle_key(full string) string {
	return module_rel_key(full, g_bundle_root)
}

// module_rel_key is FULL relative to ROOT, lexically ('../' steps where FULL
// leaves ROOT), both normalized absolute paths; FULL itself when the two
// share no first component (an absolute resolver outside the build's tree)
pub fn module_rel_key(full string, root string) string {
	// cx-private#2052: a plain key (module_path_plain) is answered without
	// normalizing it again: a relative one whose first step is not ROOT's is
	// FULL itself, an absolute one under ROOT is its tail. Every other key
	// takes the reading below. The answers are the same.
	if full != '/' && module_path_plain(full) && module_path_plain(root) && root.starts_with('/') {
		if !full.starts_with('/') {
			if !module_path_first_step_eq(full, root[1..]) {
				return full
			}
		} else if full == root {
			return ''
		} else if root == '/' {
			return full
		} else if full.len > root.len + 1 && full[root.len] == `/` && full.starts_with(root) {
			return full[root.len + 1..]
		}
	}
	f := os.norm_path(full).split('/').filter(it != '')
	r := os.norm_path(root).split('/').filter(it != '')
	if f.len == 0 || r.len == 0 || f[0] != r[0] {
		return os.norm_path(full)
	}
	mut i := 0
	for i < f.len && i < r.len && f[i] == r[i] {
		i++
	}
	mut parts := []string{}
	for _ in i .. r.len {
		parts << '..'
	}
	parts << f[i..]
	return parts.join('/')
}

// module_carried_text answers the text a built executable's payload carries
// for module NAME, under the keys its image travels by (module_image_for)
fn module_carried_text(name string) ?string {
	if t := g_bundled_modules[bundled_payload_key(name)] {
		return t
	}
	return g_bundled_modules[module_bundle_key(name)] or { return none }
}

fn module_bundled_source(key string) ?string {
	if g_bundled_modules.len == 0 {
		return none
	}
	// an absolute resolver's module is carried under its own path (the
	// build's anchored key), which a root on the same volume would turn into
	// a '../' key
	if os.is_abs_path(key) {
		// a plain key is its own normal form (cx-private#2052)
		if t := g_bundled_modules[if module_path_plain(key) { key } else { os.norm_path(key) }] {
			return t
		}
	}
	return g_bundled_modules[module_bundle_key(key)] or { return none }
}

// module_path_plain answers whether P is its own normal form on this box: not
// empty, no '\\', no empty step ('//' or a trailing '/', '/' alone aside), no
// '.' or '..' step — os.norm_path answers P itself and its steps are its
// '/'-separated parts.
fn module_path_plain(p string) bool {
	$if windows {
		// os.norm_path turns every '/' into '\\' there
		return false
	}
	if p.len == 0 || p.contains('\\') {
		return false
	}
	if p == '/' {
		return true
	}
	mut start := 0
	for i := 0; i <= p.len; i++ {
		if i == p.len || p[i] == `/` {
			n := i - start
			if n == 0 && i > 0 {
				return false
			}
			if n == 1 && p[start] == `.` {
				return false
			}
			if n == 2 && p[start] == `.` && p[start + 1] == `.` {
				return false
			}
			start = i + 1
		}
	}
	return true
}

// module_path_first_step_eq answers whether A's first '/'-step equals B's
fn module_path_first_step_eq(a string, b string) bool {
	ea := a.index_u8(`/`)
	eb := b.index_u8(`/`)
	na := if ea < 0 { a.len } else { ea }
	nb := if eb < 0 { b.len } else { eb }
	if na != nb {
		return false
	}
	for i in 0 .. na {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// module_is_build_payload answers whether `name` is a writer's module file a
// built executable carries in its payload (cx-private#1951) and `source` is
// that payload text. The build read and parsed that text into the closure it
// carries (build_module_closure), so the executable — and the build's own
// --native training run, which runs the program with the same carried
// modules — loads it as it loads a bundled text: heads only, its pure defs
// built lazily, each body parsed at its place in the file at the def's first
// call (cx-private#1934, lever 12). The same file read from disk is a
// writer's file and loads in full, checked at load.
fn module_is_build_payload(name string, source string) bool {
	if !module_is_writer_file(name) {
		return false
	}
	b := module_bundled_source(name) or { return false }
	return b.str == source.str || b == source
}

// module_parse_def parses one [?def] directive of module `name` as the load
// does, refusing a def that does not parse with the load's MODULE_PARSE
// sentence. The load and `cx build`'s carried-module check
// (module_def_bodies_check, cx-core-code#275) share it: one refusal, one site.
fn module_parse_def(name string, text string) !cx.DefNode {
	n := cx.parse_def(text) or {
		return error('MODULE_PARSE: [?def] parse failed in module `${name}`: ${err}')
	}
	return n
}

// const_order_mu guards the deferred toposort of a heads-only module
// (Module.const_order_lazy): its first const pass may run on any thread.
const const_order_mu = sync.new_mutex()

// module_const_order_cached answers the const order kept beside MOD's cached
// image by an earlier run of this executable (cx-core-code#439): the sort
// walks every def a const body reaches and parsed them (6 ms of the
// connector's start). A file that fails its trailer, or does not name each of
// MOD's consts exactly once, is not used: the caller sorts and writes it.
fn module_const_order_cached(mod &Module) ?[]string {
	if mod.const_order_file == '' || !os.exists(mod.const_order_file) {
		return none
	}
	file := os.read_file(mod.const_order_file) or { return none }
	body := module_image_cache_verified(file)
	if body == '' {
		return none
	}
	order := body.split('\n')
	if order.len != mod.consts.len {
		return none
	}
	mut seen := map[string]bool{}
	for n in order {
		if n !in mod.consts || seen[n] {
			return none
		}
		seen[n] = true
	}
	return order
}

// module_sort_heads answers every head of MOD, those left in its image decoded
fn module_sort_heads(mod &Module) map[string]&DefHead {
	return if isnil(mod.rest) { mod.heads } else { mod.rest.all_heads(mod.heads) }
}

// module_const_order_ready answers MOD's consts in topological order, sorting
// them at the first ask when the load left that to the first const pass
// (const_order_lazy). A bundled text's const cycle is a broken build, refused
// here as the eager load refuses it.
pub fn module_const_order_ready(mod &Module) ![]string {
	if !mod.const_order_lazy {
		return mod.const_order
	}
	mut mu := const_order_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	if !mod.const_order_lazy {
		return mod.const_order
	}
	t := start_trace_t()
	order := module_const_order_cached(mod) or {
		o := module_loader_toposort_consts(mod.consts, mod.defs, module_sort_heads(mod)) or {
			return error('MODULE_CONST_CYCLE: in module `${mod.name}`: ${err}')
		}
		if mod.const_order_file != '' {
			module_image_cache_write(mod.const_order_file, o.join('\n').bytes())
		}
		o
	}
	mut m := unsafe { mod }
	m.const_order = order
	m.const_order_lazy = false
	start_trace_mark('const order', mod.name, t)
	return order
}
