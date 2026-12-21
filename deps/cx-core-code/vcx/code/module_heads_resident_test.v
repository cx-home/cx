module code

import cx
import os

// module_heads_resident_test.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P3 (design issuecomment-7537354493, cause C2): a heads-only load of a
// bundled text keeps the text and, for each [?def], what a run reads before
// the def's first call; the rest is read again from the def's span at its
// first force. The live bytes a heads-only load of cx-platform/connector
// (1.1 MB of text, ~1,200 defs) adds stay within 1.5x its text.
//
// The text itself is the bundled string (static, never copied by the load),
// so the bound is on what the load builds over it. The row prints the share
// of each part (consts, lazy heads, def heads) for whoever reads the piece.

fn mhr_live() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size) - i64(u.free_bytes)
}

fn test_heads_only_connector_load_live_bytes_stay_within_its_text() {
	if lazy_module_defs_off {
		println('skip: CX_LAZY_MODULE_DEFS=0 loads every module in full')
		return
	}
	name := 'cx-platform/connector'
	// core embeds no cx-platform module (a product registers them): a core test
	// binary registers the text of the door's connector checkout, as the
	// product does at start (register_bundled_source)
	_ := bundled_stdlib_source(name) or {
		path := os.join_path(os.dir(@FILE), '..', '..', '..', 'cx-platform-connector', 'stdlib',
			'connector.cx')
		text := os.read_file(path) or {
			println('skip: no bundled connector and no checkout at ${path}')
			return
		}
		register_bundled_source(name, text) or { panic(err) }
		''
	}
	mut t := new_seeded_module_table()
	t.compact_bundled = true
	src := t.registered_sources[name] or { panic('no bundled source for ${name}') }
	l0 := mhr_live()
	mut m := load_module(src, name, mut t) or { panic('heads-only load of ${name}: ${err}') }
	l1 := mhr_live()
	assert m.compact, 'connector loads heads-only'
	load_live := l1 - l0
	mut nlazy := 0
	mut nspecs := 0
	for _, h in m.heads {
		if !isnil(h.lazy) {
			nlazy++
			nspecs += h.lazy.param_specs.len
		}
	}
	// attribution: drop each part from the module and read the live bytes again
	m.consts = map[string]cx.ConstNode{}
	l2 := mhr_live()
	mut bare := map[string]&DefHead{}
	for k, h in m.heads {
		bare[k] = &DefHead{
			scope:         h.scope
			purity:        h.purity
			has_effects:   h.has_effects
			is_idempotent: h.is_idempotent
			compensates:   h.compensates
			source:        h.source
			self_forward:  h.self_forward
			start:         h.start
		}
	}
	m.heads = bare.move()
	l3 := mhr_live()
	m.heads = map[string]&DefHead{}
	l4 := mhr_live()
	println('heads_resident: ${name} text ${src.len} B, ${m.def_names().len} defs, ${nlazy} lazy heads (${nspecs} param specs): load live ${load_live} B = consts ${l1 - l2} + lazy heads ${l2 - l3} + def heads ${l3 - l4} + rest ${l4 - l0}')
	assert load_live <= i64(src.len) * 3 / 2, 'a heads-only load of ${name} holds ${load_live} live bytes over its ${src.len}-byte text (bound 1.5x)'
}
