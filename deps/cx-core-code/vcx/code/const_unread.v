@[has_globals]
module code

import os
import cx

// const_unread.v — a `cx build --native` executable does not evaluate a const
// nothing reads (cx-home/cx-core-code#268: OUT's idle memory and start-up time
// at parity with the Go twin; "the executable holds only the program's import
// closure").
//
// A carried module's every `[?const]` was evaluated when its scope was built,
// read or not: reverse-complement's module holds two compiled patterns
// (`[?const section [$re:compile …]]`, `[?const line …]`) for its regex entry
// `main`, and run.cx calls only the streaming `write` — the built program
// compiled both at every start (CX_START_TRACE: `scope const …:section`
// 1,210 us, `…:line` 120 us; re2 in the image's run; idle RSS 8,752 KB against
// 8,160 KB with the regex entry cut out of a copy, box-2 arm64).
//
// The training run of `cx build --native` (CX_NATIVE_EMIT) evaluates every
// const as the source run does, and names in <emit>/pure-consts.txt each one
// whose evaluation is without effect and answers the same in every run: its
// body, and the body of every def it reaches — in its module or, through an
// import's alias, in another — names no impure builtin or directive (the
// purity checker's own tables: walk_impure, impure_dirs_ro,
// call_name_is_impure_builtin), no def declared impure or with effects, no
// reserved binding, no const of another module, no const of its own module
// that is not itself named there; and no module on the way refers a member of
// an import unqualified (`[only …]`). It was evaluated there and did not
// raise, so it raises in no run. The build then closes the kept names over
// the texts it carries (module_kept_defs_unread): such a const is a root only
// once its name occurs in the program, in another root, in a kept def or in a
// const that is read. The ones no text names travel in the payload
// (payload_unread_consts_key); OUT's ensure_module_scope neither parses nor
// evaluates them (CX_START_TRACE: `const unread <module>:<name>`), and the
// defs only they name are not registered. A program that can build a name at
// run time (an eval entry) keeps every def and every const, as before.
// CX_CONST_UNREAD=0 at the build carries no such list (the A/B arm): every
// const is a root and is evaluated.

// payload_unread_consts_key is the key the list travels under in a built
// executable's modules section: no module key holds a NUL.
pub const payload_unread_consts_key = '\x00module-unread-consts'

// g_unread_consts: a built executable's unread consts, module payload key ->
// names (set_bundled_modules); empty in every other process
__global g_unread_consts = map[string]KeptNames{}

// const_unread_set installs a built executable's unread consts
// (set_bundled_modules)
fn const_unread_set(unread map[string][]string) {
	mut m := map[string]KeptNames{}
	for k, names in unread {
		m[k] = KeptNames{
			names: names
		}
	}
	g_unread_consts = m.move()
}

// const_unread_names answers the consts of module NAME (keyed as
// module_image_for keys its image) a built executable does not evaluate;
// empty everywhere else
fn const_unread_names(name string) []string {
	if g_unread_consts.len == 0 {
		return []string{}
	}
	if k := g_unread_consts[bundled_payload_key(name)] {
		return k.names
	}
	if k := g_unread_consts[module_bundle_key(name)] {
		return k.names
	}
	return []string{}
}

// const_unread_build_off: CX_CONST_UNREAD=0 at the build — no list is carried
pub fn const_unread_build_off() bool {
	return os.getenv('CX_CONST_UNREAD') == '0'
}

// const_unread_decode reads the training run's pure-consts.txt: a line a
// const, its module's payload key then its name, '\x01'-separated
pub fn const_unread_decode(text string) map[string][]string {
	mut out := map[string][]string{}
	for line in text.split('\n') {
		parts := line.split('\x01')
		if parts.len != 2 || parts[0] == '' || parts[1] == '' {
			continue
		}
		if parts[1] !in out[parts[0]] {
			out[parts[0]] << parts[1]
		}
	}
	return out
}

struct UnreadTodo {
	mod   &Module = unsafe { nil }
	scope &Scope  = unsafe { nil }
	name  string
}

// const_unread_name_ok answers whether NAME, as a body of module MOD (scope S)
// names it in a call or a binding, is something an effect-free const may
// reach: a def of the module or — `alias:name` — of an import, not declared
// impure and without effects (queued on TODO: its body is read too), or a
// name no def has (a builtin the caller has cleared, a parameter, a local).
// Another module's const, and a name through an alias the scope does not
// hold, are refused.
fn const_unread_name_ok(mod &Module, s &Scope, name string, mut todo []UnreadTodo) bool {
	if name.contains(':') {
		prefix := name.all_before_last(':')
		local := name.all_after_last(':')
		// the core `cx:` module's members are builtins, not an alias's defs: a
		// pure one is admitted as the purity checker admits it (its impure
		// members are cx_module_impure_fns; the impure builtin table was read by
		// the caller) — connector's c--adapter-table reaches cx:select through
		// c--attr-selected, and every const pass of connector stayed eager
		// (cx-core-code#378 P2)
		a0 := scope_alias_of(s, prefix) or {
			// an unaliased `cx:` member: pure unless it is one of cx's impure fns
			return prefix == 'cx' && name !in cx_module_impure_fns
		}
		a := a0
		if isnil(a.mod) || isnil(a.scope) {
			return false
		}
		h := a.mod.def_head(local) or { return false }
		if h.purity == .impure_ || h.has_effects {
			return false
		}
		if const_unread_head_trusted(a.mod) {
			return true
		}
		todo << UnreadTodo{
			mod:   unsafe { a.mod }
			scope: unsafe { a.scope }
			name:  local
		}
		return true
	}
	if h := mod.def_head(name) {
		if h.purity == .impure_ || h.has_effects {
			return false
		}
		if const_unread_head_trusted(mod) {
			return true
		}
		todo << UnreadTodo{
			mod:   unsafe { mod }
			scope: unsafe { s }
			name:  name
		}
	}
	return true
}

// const_unread_body_ok answers whether a body (TEXT, parsed PROG) of module
// MOD names nothing an effect-free const may not reach. PURE holds the
// verdicts of the const's own module's earlier consts when the body is of
// that module (OWN); a def of another module that reads a const is refused.
fn const_unread_body_ok(mod &Module, s &Scope, text string, prog cx.Program, pure map[string]bool, own bool, mut todo []UnreadTodo) bool {
	for lib in mod.libs {
		if lib_referred_names(lib).len > 0 {
			return const_lazy_why(mod, 'lib referral')
		}
	}
	impure_dirs := impure_dirs_ro()
	if walk_impure(prog.body, impure_dirs) {
		return const_lazy_why(mod, 'impure directive in the body')
	}
	for tok in scan_body_for_calls(text) {
		if tok.starts_with('?') {
			if tok in impure_dirs || tok == '?lib' {
				return const_lazy_why(mod, 'directive ${tok}')
			}
			continue
		}
		if call_name_is_impure_builtin(tok) {
			return const_lazy_why(mod, 'impure builtin ${tok}')
		}
		if !const_unread_name_ok(mod, s, tok, mut todo) {
			return const_lazy_why(mod, 'call ${tok}')
		}
	}
	for tok in const_fold_bindings(text) {
		// a typed parameter (`$pattern::string`) is its name
		name := if tok.contains('::') { tok.all_before('::') } else { tok }
		if name == '' {
			continue
		}
		if name.starts_with('_') || call_name_is_impure_builtin(name) {
			return const_lazy_why(mod, 'binding ${name}')
		}
		if !name.contains(':') && name in mod.consts {
			if !own || !pure[name] {
				return const_lazy_why(mod, 'const ${name} (own=${own})')
			}
			continue
		}
		if !const_unread_name_ok(mod, s, name, mut todo) {
			return const_lazy_why(mod, 'name ${name}')
		}
	}
	return true
}

// const_unread_pure answers whether the evaluation of const CST of MOD (scope
// S; its body parsed: CBODY) is without effect and the same in every run.
// PURE holds the module's earlier consts' verdicts.
fn const_unread_pure(mod &Module, s &Scope, cst cx.ConstNode, cbody cx.Program, pure map[string]bool) bool {
	mut todo := []UnreadTodo{}
	if !const_unread_body_ok(mod, s, cst.value_source, cbody, pure, true, mut todo) {
		return false
	}
	mut seen := map[string]bool{}
	for todo.len > 0 {
		t := todo.pop()
		k := '${t.mod.name}\x00${t.name}'
		if seen[k] {
			continue
		}
		seen[k] = true
		h := t.mod.def_head(t.name) or { return const_lazy_why(t.mod, 'no head ${t.name}') }
		d := cx.parse_def_head(h.source) or { return const_lazy_why(t.mod, 'head parse ${t.name}') }
		body := if d.body.len > 0 || d.body_end <= d.body_start {
			d.body
		} else {
			h.source[d.body_start..d.body_end]
		}
		prog := code_parse_program(body) or { return const_lazy_why(t.mod, 'body parse ${t.name}') }
		own := voidptr(t.mod) == voidptr(mod)
		if !const_unread_body_ok(t.mod, t.scope, h.source, prog, pure, own, mut todo) {
			return const_lazy_why(t.mod, 'in def ${t.name}')
		}
	}
	return true
}

// const_unread_record names const CST in the training run's pure-consts.txt
// when its evaluation — done, without a raise — is without effect
// (const_unread_pure) and its module is one the build carries; answers
// whether it was named.
fn const_unread_record(mod &Module, s &Scope, cst cx.ConstNode, cbody cx.Program, pure map[string]bool) bool {
	if const_fold_emit_dir == '' {
		return false
	}
	key := module_image_key(mod.name) or { return false }
	if !const_unread_pure(mod, s, cst, cbody, pure) {
		return false
	}
	mut f := os.open_append(os.join_path(const_fold_emit_dir, 'pure-consts.txt')) or {
		return false
	}
	defer {
		f.close()
	}
	f.write_string('${key}\x01${cst.name}\n') or { return false }
	return true
}

// const_unread_head_trusted: a def of a bundled module loaded heads-only is
// judged by its head (pure, no effects) without parsing its body. Its body is
// checked against that head at its first build, and a bundled text that fails
// it is a broken build (module_lazy.v), so a body that is not pure never runs.
// Walking the bodies parsed every def a const reaches at each load —
// connector's c--adapter-table: 27 defs, 2.4 MB allocated, ~3.8 ms
// (cx-core-code#378). CX_LAZY_CONST_WALK=1 walks them as before.
fn const_unread_head_trusted(m &Module) bool {
	return !isnil(m) && m.purity_deferred && !const_unread_walk_on
}

const const_unread_walk_on = os.getenv('CX_LAZY_CONST_WALK') == '1'
