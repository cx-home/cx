module main

import os
import cx
import code

// build_lib_check refuses a program whose path-form [?lib] closure the run
// refuses, with the run's own sentence (cx-private#2049, box-2 ruling (a): one
// refusal, one sentence everywhere): a top-level [?lib] the lib parser rejects
// is its parse refusal; a module file that cannot be read, a module text the
// loader cannot scan, or a [?lib] form in a module the loader cannot parse is
// the run's resolve refusal at the line and column of the program's [?lib]
// that reached it, each module between named as the load names it — the
// loader's own messages (code.module_file_source, code.module_scan_named,
// code.module_parse_lib, code.module_lib_resolve_failed) read through the
// run's own wrapper (code.lib_refusal_at), in the load's order (each module's
// [?lib]s in turn, depth first). Before, the build printed the inner message
// alone (`cannot be carried: failed to open file …`, `CXLIB_PARSE: …`). A
// registered-name [?lib] the run refuses (code.module_registered_refusal,
// cx-core-code#267), the program's or a path-form module's, is refused the
// same way: the cx.lock is the one beside the program, where the run reads it.
// build_module_closure then carries the closure as before.
fn build_lib_check(prog string, src string) ! {
	top := os.real_path(prog)
	mut seen := map[string]bool{}
	dirs := code.module_loader_scan_directives(src) or { return }
	for d in dirs {
		if d.kind != .lib {
			continue
		}
		p := cx.position_advanced_by(cx.Position{ offset: 0, line: 1, col: 1 }, src[..d.start])
		lib := cx.parse_lib(d.text) or {
			return error('${prog}: ${code.lib_refusal_at(true, err.msg(), p.line, p.col)}')
		}
		build_lib_check_follow(top, lib, []string{}, mut seen, os.dir(top)) or {
			return error('${prog}: ${code.lib_refusal_at(false, err.msg(), p.line, p.col)}')
		}
		// a module the load refuses for purity (#1298): OUT defers that check
		// to a def's first build, which cannot refuse (cx-private#2049)
		if lib.resolver_kind == .file_path {
			name := lib.resolver_source
			full := os.norm_path(if os.is_abs_path(name) { name } else { os.join_path(os.dir(top), name) })
			if text := code.module_file_source(full, name) {
				code.module_build_load_check(full, text) or {
					return error('${prog}: ${code.lib_refusal_at(false, err.msg(), p.line, p.col)}')
				}
			}
		}
	}
}

// build_lib_check_follow reads the path-form module `lib` names from the
// module at `from` (resolved against that module's directory, as the loader
// resolves it), then that module's own [?lib]s in turn. `via` names the
// modules whose load reached it, outermost first; a failure is wrapped in each,
// innermost first, as the load wraps it.
fn build_lib_check_follow(from string, lib cx.LibNode, via []string, mut seen map[string]bool, lock_dir string) ! {
	// a registered name the run refuses (cx-core-code#267): the loader's
	// message, wrapped as the load wraps it
	if lib.resolver_kind == .registered_name {
		if msg := code.module_registered_refusal(lib.resolver_source, lock_dir) {
			return error(build_lib_check_wrap(via, msg))
		}
		return
	}
	if lib.resolver_kind != .file_path {
		return
	}
	name := lib.resolver_source
	full := os.norm_path(if os.is_abs_path(name) { name } else { os.join_path(os.dir(from), name) })
	if seen[full] {
		return
	}
	seen[full] = true
	text := code.module_file_source(full, name) or {
		return error(build_lib_check_wrap(via, err.msg()))
	}
	ds := code.module_scan_named(text, full) or {
		return error(build_lib_check_wrap(via, err.msg()))
	}
	mut libs := []cx.LibNode{}
	for d in ds {
		if d.kind == .lib {
			libs << code.module_parse_lib(full, d.text) or {
				return error(build_lib_check_wrap(via, err.msg()))
			}
		}
	}
	mut inner := via.clone()
	inner << full
	for l in libs {
		build_lib_check_follow(full, l, inner, mut seen, lock_dir)!
	}
}

fn build_lib_check_wrap(via []string, msg string) string {
	mut m := msg
	for i := via.len - 1; i >= 0; i-- {
		m = code.module_lib_resolve_failed(via[i], m)
	}
	return m
}
