@[has_globals]
module code

import cx
import crypto.sha256
import os

// cx-private#1977 (module-load memory): a bundled module a program imports is
// compacted once its load is done. The loader parses every [?def] into a
// DefNode (640 bytes, plus its parameters at 384 bytes each, their type trees,
// the body text) because the static purity check and the module scope need
// them; after that a run reads only a def's visibility, purity and command
// flags, and — for a def the module scope builds lazily (cx-core-code#145) —
// the fields its lazy closure carries before the first call. A compacted
// module keeps that and the def's source text; the DefNode is parsed again
// from the text, once, when a def is first called (LazyDef.force) or when a
// reader needs the whole node (def_full). Loading the six modules of
// json-codec kept 1.31 MB live; the DefNodes were most of it.
//
// Only a program's own module table compacts (ModuleTable.compact_bundled, set
// by new_env); a writer's module file (`[?lib './rt.cx']`) never does, and a
// table a tool or a test builds keeps every DefNode in `defs`.

// DefHead is what a compacted module keeps of one [?def].
@[heap]
pub struct DefHead {
pub:
	scope         ?string
	purity        cx.Purity
	has_effects   bool
	is_idempotent bool
	compensates   string
	// source: the def's [?def …] text, re-parsed by def_full
	source string
	// self_forward: the def forwards to the builtin of its own name
	// (is_self_builtin_forward) — the module scope registers the builtin
	self_forward bool
	// lazy: the lazy closure's fields, for a def module_def_lazy_ok admits
	// (nil for a def the module scope builds eagerly from def_full)
	lazy &LazyHead = unsafe { nil }
	// start: the byte offset of the def span's opening `[` in the module
	// source, recorded by the loader's scan (cx-private#1934 lever 12: a
	// lazy def of a writer's file parses its body at its place in the file
	// from this offset, so no force scans the file for every def's
	// position); -1 when unknown (a module compacted after a full load)
	start int = -1
	// lazy_img / lazy_at (cx-private#2068): a built executable's lazy def keeps
	// its LazyHead in the module image, undecoded — lazy_at is the record's
	// offset in lazy_img (the image itself, never copied), -1 when the head
	// was read from text (`lazy` then holds it). lazy_head() decodes it.
	lazy_img []u8
	lazy_at  int = -1
	// lazy_text (cx-core-code#378 P3): a heads-only load of a bundled text keeps
	// a lazy def's LazyHead in the def's own text — its parameters, their specs
	// (each default's parsed program) and its caps are read from `source` at the
	// def's first value read (closure_full), as a built executable's are read
	// from its image; until then the head holds only its flags and its span
	lazy_text bool
}

// lazy_heads_off is P3's eager arm (CX_LAZY_HEADS=0): a heads-only load builds
// each lazy def's LazyHead at the load, as before cx-core-code#378 P3.
const lazy_heads_off = os.getenv('CX_LAZY_HEADS') == '0'

// lazy_pending reports whether the def is lazy with its LazyHead still in the
// module image (cx-private#2068).
@[inline]
pub fn (h &DefHead) lazy_pending() bool {
	return h.lazy_at >= 0 || h.lazy_text
}

// lazy_head answers the def's LazyHead: the one read from text, else the one
// its image record holds, decoded (once per call — closure_full keeps what it
// builds from it; nil for an eager def).
pub fn (h &DefHead) lazy_head(name string) &LazyHead {
	if h.lazy_text {
		def := cx.parse_def_head(h.source) or {
			panic('cx: the lazy head of `${name}` no longer parses from its text (cx-core-code#378): ${err}')
		}
		return module_def_lazy_head(def)
	}
	if h.lazy_at < 0 {
		return h.lazy
	}
	return mi_lazy_head(h.lazy_img, h.lazy_at, name, h.purity, h.has_effects) or {
		panic('cx: module image: the lazy head of `${name}` does not decode (cx-private#2068): ${err.msg()}')
	}
}

// LazyHead is the part of a lazy def's closure read before its first call —
// module_def_lazy_closure's fields other than the scope and the LazyDef. Its
// arrays are shared with every closure built from it (Closure's fields are
// immutable).
@[heap]
pub struct LazyHead {
pub:
	params          []string
	is_variadic     bool
	param_specs     []ParamSpec
	returns_type    string
	has_effects     bool
	ext             &ClosureExt = unsafe { nil }
	declared_impure bool
	is_memo         bool
}

// module_def_lazy_head builds a lazy def's LazyHead from its DefNode.
fn module_def_lazy_head(def cx.DefNode) &LazyHead {
	return &LazyHead{
		params:          def_param_names(def)
		is_variadic:     def_is_variadic(def)
		param_specs:     def_param_specs(def)
		returns_type:    def.returns_type_source or { '' }
		has_effects:     def.has_effects
		ext:             closure_def_ext(def_effect_caps(&def), 0, '')
		declared_impure: def.purity == .impure_
		is_memo:         def.is_memo
	}
}

// module_compact replaces a bundled module's DefNodes with DefHeads (run by
// load_module before the module is published, so no reader sees it half-done).
fn module_compact(mut mod Module) {
	if mod.compact || lazy_module_defs_off {
		return
	}
	if module_is_writer_file(mod.name) && !module_is_build_payload(mod.name, mod.source) {
		return
	}
	mut heads := map[string]&DefHead{}
	for name, def in mod.defs {
		_ := def.source or { return }
		// a module compacted after a full load: the span offsets are not kept
		heads[name] = module_def_head(mod, def, -1, false)
	}
	mod.heads = heads.move()
	mod.defs = map[string]cx.DefNode{}
	mod.compact = true
}

// module_def_head is the DefHead a compacted module keeps of one parsed
// [?def] (`def.source` is set: every def the loader parses carries its text).
// TEXT_HEAD: a heads-only load of a bundled text — a lazy def's LazyHead is
// left in its text (lazy_text, cx-core-code#378 P3).
fn module_def_head(mod &Module, def cx.DefNode, start int, text_head bool) &DefHead {
	src := def.source or { '' }
	// a head parse (cx.parse_def_head) leaves the body out: read it in place
	body := if def.body.len > 0 || def.body_end <= def.body_start {
		def.body
	} else {
		module_loader_view(src, def.body_start, def.body_end - def.body_start)
	}
	self_forward := is_self_builtin_forward_body(def.name, body, def)
	mut lazy := &LazyHead(unsafe { nil })
	mut lazy_text := false
	if !self_forward && module_def_lazy_ok(mod, def) {
		if text_head && !lazy_heads_off {
			lazy_text = true
		} else {
			lazy = module_def_lazy_head(def)
		}
	}
	return &DefHead{
		scope:         def.scope
		purity:        def.purity
		has_effects:   def.has_effects
		is_idempotent: def.is_idempotent
		compensates:   def.compensates
		source:        src
		self_forward:  self_forward
		lazy:          lazy
		start:         start
		lazy_text:     lazy_text
	}
}

// module_load_heads_only answers whether load_module keeps only heads for
// `name`: a program's own table (compact_bundled) loading a BUNDLED module's
// own text — a cx-stdlib or product module, or a codec surface — with the
// lazy build on. Such a module's DefNodes were parsed, checked and then
// dropped by module_compact; a heads-only load drops each as it is parsed,
// so they never all live at once, and it defers the static purity check
// (#1298) to each def's materialisation (module_def_purity_check).
//
// The verdict is the same. The check classifies every call by its callee's
// DECLARED purity (a sibling's or an imported member's head) and walks a pure
// sibling's body only to find what checking that sibling finds, so checking
// each def before its first run refuses exactly the defs the load-time check
// refused, each before its own first run — and a def that passes calls no
// impure code of its own, so nothing impure has run when a callee refuses. A bundled text never fails it: the
// loader's tests load every bundled module through the load-time check
// (test_module_heads_only_load_matches_the_full_load). Any other module —
// a writer's file, a fetched module, a text a tool or test registered under
// a bundled name — loads in full and is checked at load as before.
fn module_load_heads_only(table ModuleTable, name string, source string, digest string) bool {
	if !table.compact_bundled || lazy_module_defs_off {
		return false
	}
	if module_is_writer_file(name) {
		// a built executable's own module (cx-private#1934 lever 12): the
		// build's training run loaded this text through the load-time check
		if module_is_build_payload(name, source) {
			return true
		}
		// a module file read off disk (cx-core-code#378): heads-only once THIS
		// cx has loaded the same bytes through the whole load-time check — a
		// def that does not parse or check is still refused at its load, and
		// an edited file (a new digest) is checked whole again
		return table.path_read[name] && module_path_checked(digest)
	}
	if b := bundled_stdlib_source(name) {
		return b.str == source.str || b == source
	}
	if name.starts_with('cx-stdlib/') {
		fmt := name.all_after('cx-stdlib/')
		if fmt in bundled_codec_module_names() {
			return codec_module_source(fmt) == source
		}
	}
	return false
}

// module_def_purity_check runs the static purity check (#1298) on one def of
// a module whose load deferred it (purity_deferred), before the def is first
// built: a sibling classifies by its declared purity (its head), an imported
// member by its module's head. A fresh checker per def, so two threads that
// build two defs at once share nothing but the read-only heads.
pub fn module_def_purity_check(mod &Module, def &cx.DefNode) ! {
	if !mod.purity_deferred || def.purity == .impure_ {
		return
	}
	mut checker := new_purity_checker([])
	checker.sib_mod = unsafe { mod }
	checker.check_def(def) or { return error('MODULE_PURITY: in module `${mod.name}`, def `${def.name}`: ${err.msg()}') }
}

// def_names answers the module's [?def] names (in no order).
pub fn (m Module) def_names() []string {
	if m.compact {
		if !isnil(m.rest) {
			// the heads left in the image too, in the text's order
			return m.rest.all_names()
		}
		return m.heads.keys()
	}
	return m.defs.keys()
}

// has_def answers whether the module declares a [?def] `name`.
pub fn (m Module) has_def(name string) bool {
	if m.compact {
		return name in m.heads || (!isnil(m.rest) && m.rest.has(name))
	}
	return name in m.defs
}

// def_head answers a [?def]'s head: its own on a compacted module, else one
// read from its DefNode (with no lazy fields).
pub fn (m Module) def_head(name string) ?DefHead {
	if m.compact {
		h := m.heads[name] or {
			if !isnil(m.rest) {
				return m.rest.find(name)
			}
			return none
		}
		return *h
	}
	d := m.defs[name] or { return none }
	return DefHead{
		scope:         d.scope
		purity:        d.purity
		has_effects:   d.has_effects
		is_idempotent: d.is_idempotent
		compensates:   d.compensates
		source:        d.source or { '' }
	}
}

// module_def_scope answers whether module M declares a [?def] NAME and the
// scope it declares, read in place — def_head copies the head (a heap copy on
// a compacted module), and the alias lookup of every imported member's call
// asks only this (scope_alias_member_ptr)
pub fn module_def_scope(m &Module, name string) (bool, ?string) {
	if isnil(m) {
		return false, none
	}
	if m.compact {
		hp := unsafe { &&DefHead(m.heads.value_ptr(name)) }
		if isnil(hp) || isnil(*hp) {
			if !isnil(m.rest) {
				return m.rest.scope_of(name)
			}
			return false, none
		}
		return true, (*hp).scope
	}
	dp := unsafe { &cx.DefNode(m.defs.value_ptr(name)) }
	if isnil(dp) {
		return false, none
	}
	return true, dp.scope
}

// g_def_text_reads counts the defs def_full parsed from their text while
// g_br_probe is on (module_image_cache_test.v, cx-core-code#456)
__global g_def_text_reads u64

// g_force_text_parses counts the texts a def's build parsed — its whole text (def_full), its head
// (def_of_head) or its body (module_def_body_parse_from); a force from a kept record parses none
// (https://github.com/cx-home/cx-platform-connector/issues/61 slice S2)
__global g_force_text_parses u64

// def_full answers a [?def]'s whole DefNode — on a compacted module, parsed
// again from its source text (the same text and parser as the load's Pass 1).
pub fn (m Module) def_full(name string) ?cx.DefNode {
	if m.compact {
		g_force_text_parses++
		if g_br_probe {
			g_def_text_reads++
		}
		src := if h := m.heads[name] {
			h.source
		} else if !isnil(m.rest) {
			rh := m.rest.find(name) or { return none }
			rh.source
		} else {
			return none
		}
		return cx.parse_def(src) or {
			panic('cx: compacted module def `${name}` of `${m.name}` no longer parses (cx-private#1977): ${err}')
		}
	}
	return m.defs[name] or { return none }
}

// new_program_module_table is a program's own loader state (new_env): the
// seeded table, compacting the bundled modules it loads.
fn new_program_module_table() ModuleTable {
	mut t := new_seeded_module_table()
	t.compact_bundled = true
	return t
}

// ── checked path-module digests (cx-core-code#378) ──────────────────────────
//
// A path-form module (`[?lib './x.cx']`) loads in full: its text is a
// writer's, so the load parses and checks every [?def] — a 1 MB library held
// ~60 MB at its load against ~15 MB for the same text loaded by its bundled
// name. A load that passed the whole check records the text's digest under
// this cx's identity; a later load of the same bytes by the same cx is
// heads-only, as a bundled module's (the verdict is the same: the text parsed
// and checked, and each def is purity-checked again before its first run).
// The record is an empty file named <digest>-<cx identity> under
// <cache dir>/cx-modules-checked; a missing, unreadable or unwritable cache
// only means the full load again. CX_LAZY_MODULE_DEFS=0 turns it off with
// the rest of the lazy load.

fn module_cx_identity() string {
	if g_module_cx_identity == '' {
		exe := os.executable()
		mut id := exe
		if st := os.stat(exe) {
			id += '\x00${st.size}\x00${st.mtime}'
		}
		g_module_cx_identity = sha256.hexhash(id)[..16]
	}
	return g_module_cx_identity
}

fn module_path_check_record(digest string) string {
	return os.join_path(os.cache_dir(), 'cx-modules-checked', '${digest}-${module_cx_identity()}')
}

// module_path_checked answers whether this cx loaded a module text of this
// digest through the whole load-time check before.
fn module_path_checked(digest string) bool {
	return digest != '' && os.exists(module_path_check_record(digest))
}

// module_path_mark_checked records that a module text of this digest passed
// the whole load-time check (best effort: a failed write is a full load next).
fn module_path_mark_checked(digest string) {
	if digest == '' {
		return
	}
	rec := module_path_check_record(digest)
	if os.exists(rec) {
		return
	}
	os.mkdir_all(os.dir(rec)) or { return }
	os.write_file(rec, '') or {}
}
