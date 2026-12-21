module code

import cx

// module_def_texts_test.v — cx-home/cx-core-code#268 (a built executable's idle
// memory at parity with the Go twin). A carried module's heads point into its
// text, and a lazy def's first call parses its [?def] form there: a built
// n-body calls argv, exit (cx-stdlib/env), to-int, format (cx-stdlib/strings)
// and write-file (cx-stdlib/io), and its run read a 16 KB __LINKEDIT page of
// each of those module texts for a few hundred bytes of it (le/le_trace3 on
// native-268/stack-r52 47fa4daec, box-2 arm64: pages 45, 46 and 51, each first
// touched by cx__def_parse under LazyDef_force). `cx build` now carries the
// text of every kept def (module_kept_defs) in one payload entry next to the
// index, and a module loaded from its image takes a kept def's source from it.

const dt_mod = '[; a module ]
[?def used scope=public pure ($x) [$helper $x]]
[?def helper scope=private pure ($x) [+ $x 1]]
[?def unused scope=public pure ($x) $x]
[?def other scope=public pure ($x) [* $x 2]]
'

fn dt_span(src string, name string) string {
	for sp in module_loader_scan_spans(src) or { panic('the sample scans') } {
		if sp.kind == .def && keep_def_name(sp.text) == name {
			return sp.text
		}
	}
	panic('no def ${name}')
}

fn dt_inside(s string, src string) bool {
	a := u64(voidptr(s.str))
	b := u64(voidptr(src.str))
	return a >= b && a < b + u64(src.len)
}

fn test_the_kept_texts_travel_in_the_payload_and_back() {
	keep := {
		'bundled:t/m': ['helper', 'used']
		'bundled:t/e': []string{}
	}
	entry := module_kept_texts(keep, {
		'bundled:t/m': dt_mod
		'bundled:t/e': dt_mod
	})
	assert entry != '', 'two kept defs carry their texts'
	got := module_def_texts_decode(entry) or { panic('the entry does not decode') }
	assert got.keys() == ['bundled:t/m'], 'a module with an empty kept set carries no text: ${got.keys()}'
	assert 'bundled:t/m' in got
	m := got['bundled:t/m'].clone()
	assert m.len == 2, '${m.keys()}'
	for n in ['used', 'helper'] {
		assert m[n] == dt_span(dt_mod, n), '${n}: ${m[n]}'
	}
	// the index sits in front of the texts: the start reads it, not the texts
	assert entry.index('[?def') or { -1 } > entry.index('helper') or { -1 }
	// a cut entry decodes to nothing (every module then reads its own text)
	for cut in [entry[..entry.len - 1], entry[..3], 'x\nab'] {
		if c := module_def_texts_decode(cut) {
			assert false, 'a cut entry decoded to ${c.keys()}'
		}
	}
	assert module_kept_texts({
		'bundled:t/m': []string{}
	}, {
		'bundled:t/m': dt_mod
	}) == ''
}

fn test_a_kept_def_parses_from_the_carried_text_not_the_module_text() {
	src := dt_mod.clone()
	img := module_heads_image('t/m', src)
	assert img.len > 0, 'the sample has an image'
	digest := module_source_digest(src)
	module_def_texts_set(module_kept_texts({
		'bundled:t/m': ['helper', 'used']
	}, {
		'bundled:t/m': dt_mod
	}))
	defer {
		module_def_texts_set('')
	}
	h := module_heads_from_image('t/m', src, digest, img) or { panic(err) }
	for n in ['used', 'helper'] {
		hd := h.heads[n] or { panic('no head ${n}') }
		assert hd.source == dt_span(src, n), n
		assert !dt_inside(hd.source, src), '${n}: its source is a view into the module text'
	}
	for n in ['unused', 'other'] {
		hd := h.heads[n] or { panic('no head ${n}') }
		assert hd.source == dt_span(src, n), n
		assert dt_inside(hd.source, src), '${n}: an unkept def reads the module text'
	}
	// what parses from the carried text is what parsed from the module's
	for n in ['used', 'helper'] {
		hd := h.heads[n] or { panic(n) }
		a := cx.parse_def(hd.source) or { panic('${n}: the carried text does not parse') }
		b := cx.parse_def(dt_span(src, n)) or { panic(n) }
		assert a.name == b.name && a.body == b.body && a.params.len == b.params.len, n
	}
}

fn test_a_carried_text_of_another_length_is_not_taken() {
	src := dt_mod.clone()
	img := module_heads_image('t/m', src)
	// an entry whose text for `used` is not its span's length
	t := '[?def used scope=public pure ($x) $x]'
	ix := 'bundled:t/m\x01used\x010\x01${t.len}'
	module_def_texts_set('${ix.len}\n${ix}${t}')
	defer {
		module_def_texts_set('')
	}
	h := module_heads_from_image('t/m', src, module_source_digest(src), img) or { panic(err) }
	hd := h.heads['used'] or { panic('no head') }
	assert dt_inside(hd.source, src), 'a carried text whose length is not the span is not the def'
}
