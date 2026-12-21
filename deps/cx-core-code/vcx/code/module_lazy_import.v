module code

import os
import sync
import cx

// module_lazy_import.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P1 (cause C1 of the design, issuecomment-7537354493): a bundled
// module loaded heads-only binds each of its `[?lib]` imports by NAME, and
// the imported module is loaded — its text read and parsed, its scope built,
// its consts evaluated — at the first read of the alias: a member call
// (scope_alias_member_ptr), a const read, a call-resolution or purity
// question about one of its members. `[?lib 'cx-platform/connector']` loaded
// all 27 of connector's imports at its own load, used or not: 30 module
// parses, ~4 MB of the by-name load's 16 MB above an env-only program.
//
// Only an import by registered name with no `[only …]` clause is lazy: a
// path-form import's text is the writer's and is checked at [?lib], and an
// `[only …]` clause refers members into the importer's scope as it is built.
// A bundled text is fixed at the build, so a refusal its import would raise
// (an unknown name, a cycle) is a broken build, raised at the first read
// (as a lazy def's body refusal is, module_lazy.v).
//
// CX_LAZY_IMPORTS=0 loads every import at the importer's load (the A/B arm
// of the #378 row).
const lazy_imports_off = os.getenv('CX_LAZY_IMPORTS') == '0'

// LazyImport is one import alias not loaded yet. It is shared by every copy
// of the ScopeAlias that holds it (a spawned scope's aliases are a clone), so
// the load is once per alias and every copy reads its answer.
@[heap]
pub struct LazyImport {
pub:
	lib cx.LibNode
	// importer: the module whose [?lib] this is (nil for a program scope's
	// transitive alias, register_module_members)
	importer &Module = unsafe { nil }
	st       &ProgramState = unsafe { nil }
	// pscope / budget: the program scope and evaluation budget of the env the
	// alias was bound in — the env the import's scope is built in
	pscope &Scope      = unsafe { nil }
	budget &EvalBudget = unsafe { nil }
mut:
	mu &sync.Mutex = sync.new_mutex()
	// mod then scope, each published by a pointer-width atomic store; scope
	// non-nil means both are
	mod   &Module = unsafe { nil }
	scope &Scope  = unsafe { nil }
}

// module_import_lazy_ok: whether an import of a heads-only (bundled) module
// is bound lazily.
fn module_import_lazy_ok(lib cx.LibNode) bool {
	if lazy_imports_off || lib.resolver_kind != .registered_name {
		return false
	}
	if _ := lib.only_imports {
		return false
	}
	// an import of a module this build compiles out (a pack the embed / cli
	// profile leaves out) stays eager: the eager path owns its typed refusal
	// (CXER0213 at the [?lib], or its bundled-importer allowance), which a
	// deferred load could only raise as a panic at the first read
	// (test-profile-gate's embed row, cx-core-code#378 revert 12-10)
	if _ := module_not_in_build(lib.resolver_source) {
		return false
	}
	return lib.only_aliases.len == 0
}

fn new_lazy_import(lib cx.LibNode, importer &Module, env &MatchEnv) &LazyImport {
	return &LazyImport{
		lib:      lib
		importer: unsafe { importer }
		st:       env.state
		pscope:   env.scope
		budget:   env.eval_budget
	}
}

// resolved answers the alias's module and scope, loading a lazy import at its
// first read.
@[inline]
fn (a &ScopeAlias) resolved() (&Module, &Scope) {
	if isnil(a.lazy) {
		return a.mod, a.scope
	}
	return a.lazy.force()
}

// peek_scope answers the alias's scope without loading a lazy import (nil
// while it is not loaded): a reader that searches what is built already.
@[inline]
fn (a &ScopeAlias) peek_scope() &Scope {
	if isnil(a.lazy) {
		return a.scope
	}
	p := C.atomic_load_ptr(unsafe { voidptr(&a.lazy.scope) })
	return unsafe { &Scope(p) }
}

fn (l &LazyImport) force() (&Module, &Scope) {
	p := C.atomic_load_ptr(unsafe { voidptr(&l.scope) })
	if p != unsafe { nil } {
		return l.mod, unsafe { &Scope(p) }
	}
	mut li := unsafe { l }
	li.mu.lock()
	defer {
		li.mu.unlock()
	}
	q := C.atomic_load_ptr(unsafe { voidptr(&l.scope) })
	if q != unsafe { nil } {
		return l.mod, unsafe { &Scope(q) }
	}
	t_force := start_trace_t()
	mut st := l.st
	sub := st.module_resolve(l.lib) or {
		panic('cx-err:CXER0212 [?lib] ${l.lib.resolver_source}: ${err.msg()} (cx-core-code#378)')
	}
	if !isnil(l.importer) {
		module_import_mods_set(l.importer, module_call_prefix(l.lib), sub)
	}
	mut env := MatchEnv{
		state:       l.st
		scope:       l.pscope
		eval_budget: l.budget
	}
	sc := ensure_module_scope(sub, mut env) or {
		panic('cx-err:CXER0212 [?lib] ${l.lib.resolver_source}: ${err.msg()} (cx-core-code#378)')
	}
	lazy_import_store_barrier(l)
	C.atomic_store_ptr(unsafe { voidptr(&li.mod) }, voidptr(sub))
	C.atomic_store_ptr(unsafe { voidptr(&li.scope) }, voidptr(sc))
	lazy_import_store_barrier(l)
	start_trace_mark('import force', '${module_name_of(l.importer)}:${l.lib.resolver_source}',
		t_force)
	return sub, sc
}

fn module_name_of(m &Module) string {
	return if isnil(m) { '' } else { m.name }
}

// lazy_import_store_barrier is the collector's write barrier for the pointer
// stores into `l` (see lazy_def_store_barrier: a LazyImport built at [?lib]
// may be in the collector's permanent generation by its first read).
@[inline]
fn lazy_import_store_barrier(l &LazyImport) {
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&l.mod) })
		vgc_wb_store(unsafe { voidptr(&l.scope) })
	}
}

// lazy_import_mods_mu guards every Module.import_mods read and write: a lazy
// import fills its importer's map at its first read, on any thread.
const lazy_import_mods_mu = sync.new_mutex()

fn module_import_mods_set(m &Module, prefix string, sub &Module) {
	mut mu := lazy_import_mods_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	mut mm := unsafe { m }
	if prefix !in mm.import_mods {
		mm.import_mods[prefix] = unsafe { sub }
	}
}

// module_import_mod answers the module the import `prefix` of M resolved to,
// for the purity check of one of M's defs (purity_checker.v): a lazy import
// not loaded yet is loaded heads-only here — its heads answer the purity
// question — through the program state M's scope was built in.
fn module_import_mod(m &Module, prefix string) ?&Module {
	{
		mut mu := lazy_import_mods_mu
		mu.lock()
		defer {
			mu.unlock()
		}
		if prefix in m.import_mods {
			return unsafe { m.import_mods[prefix] }
		}
	}
	if isnil(m.lazy_st) || !m.purity_deferred {
		return none
	}
	for lib in m.libs {
		if module_call_prefix(lib) != prefix || !module_import_lazy_ok(lib) {
			continue
		}
		mut st := m.lazy_st
		sub := st.module_resolve(lib) or { return none }
		module_import_mods_set(m, prefix, sub)
		return sub
	}
	return none
}
