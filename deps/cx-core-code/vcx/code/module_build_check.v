module code

import cx

// module_def_bodies_check is `cx build`'s load check of a module the build
// carries from a writer's file (cx-core-code#275): every def parsed and every
// def body parsed at its place in the file, as the load parses them when
// `cx PROG.cx` loads the module, and the first that does not parse refused
// with the load's own refusal (module_parse_def, module_def_body_load: the same
// sites, so the build and the load cannot drift apart). The built executable
// builds a carried module's defs lazily (cx-private#1934 lever 12), each at its
// first call, so without this check a program that calls only the module's
// sound defs ran where `cx` refuses the module.
pub fn module_def_bodies_check(name string, source string) ! {
	mut mod := &Module{
		name:   name
		source: source
		defs:   map[string]cx.DefNode{}
		consts: map[string]cx.ConstNode{}
	}
	mut order := []string{}
	for d in module_loader_scan_directives(source)! {
		if d.kind != .def {
			continue
		}
		n := module_parse_def(name, d.text)!
		if n.name !in mod.defs {
			order << n.name
		}
		mod.defs[n.name] = n
	}
	starts := module_def_span_starts(mod)
	for dn in order {
		def := mod.defs[dn] or { continue }
		if is_self_builtin_forward(dn, def) {
			continue
		}
		module_def_body_load(mod, dn, def, starts)!
	}
}

// module_build_load_check is `cx build`'s full load of a module the program's
// top-level [?lib] reaches from a writer's file, as `cx PROG.cx` loads it at
// that [?lib]: its [?lib] closure read from disk and every module's static
// purity check (#1298) run at load (cx-private#2049). A built executable loads
// a carried module heads-only (cx-private#1934 lever 12) and defers that check
// to each def's first build, which cannot refuse — so a module cx refuses for
// purity is refused by the build, with the load's own message (the caller
// wraps it as the run does, lib_refusal_at). Only a purity refusal is
// answered: every other load refusal is build_lib_check's or the run's own,
// read elsewhere. The build reads the program's files with every grant (the
// closure is what it carries); the process's grant is restored.
pub fn module_build_load_check(full string, text string) ! {
	saved := g_active_caps
	caps_set_all()
	defer {
		g_active_caps = saved
		caps_tl_restore(voidptr(caps_tl_off))
	}
	mut t := new_module_table()
	load_module(text, full, mut t) or {
		if err.msg().contains('MODULE_PURITY') {
			return err
		}
	}
}
