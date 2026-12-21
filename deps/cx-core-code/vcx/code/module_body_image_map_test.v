module code

import cx
import os

// module_body_image_map_test.v — slice S2 of https://github.com/cx-home/cx-platform-connector/issues/61
// (DESIGN-61 (4)): a force reads the module's body-image file and nothing else. A later run of
// the same executable forces a def from its record: the file is not read into the heap whole
// (it was read, kept for the process, and every record copied a second time — twice the file
// for one force), and the def's head comes from the record, so a force parses no text.

// mbm_text: a module of N pure defs whose bodies are a few hundred bytes each
fn mbm_text(n int) string {
	mut b := []string{cap: n}
	for i in 0 .. n {
		b << '[?def d${i} scope=public pure [returns string] (\$a \$b)\n  [?let [= \$t [+ \$a ${i}]] [= \$u [* \$t 2]] [= \$w [\$concat "row-${i}-" [\$string \$u]]]\n    [?if [> \$t 10] [then [?str "{\$w}/{\$b}/big-${i}"]] [else [?str "{\$w}/{\$b}/small-${i}"]]]]]'
	}
	return b.join('\n')
}

// mbm_module: module NAME of text SRC as a later run of this executable meets it — heads-only,
// filled from its cached image, nothing forced (mkd_module of module_image_cache_test.v, for
// every def of the text)
fn mbm_module(name string, src string) &Module {
	mut m := &Module{
		name:        name
		source:      src
		scope_key:   module_source_digest(src)
		defs:        map[string]cx.DefNode{}
		consts:      map[string]cx.ConstNode{}
		libs:        []cx.LibNode{}
		const_order: []string{}
		compact:     true
		heads:       map[string]&DefHead{}
	}
	m.const_order_file = module_image_cache_path(name, m.scope_key) + '.order'
	for dd in module_scan_named(src, name) or { panic(err) } {
		if dd.kind != .def {
			continue
		}
		d := cx.parse_def_head(dd.text) or { panic(err) }
		m.heads[d.name] = module_def_head(m, d, 0, true)
	}
	return m
}

fn mbm_force(m &Module, name string) &Closure {
	mut l := &LazyDef{
		mod:  m
		name: name
		ds:   &Scope{}
	}
	return l.force()
}

fn mbm_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-mbm-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.setenv('CX_MODULE_CACHE', d, true)
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	return d
}

// a module image of 1,000 defs: one force of a later run adds at most 64 KB of private bytes
// (today the whole file is read into the heap and every record copied again)
fn test_one_force_of_a_1000_def_image_adds_at_most_64_kb() {
	if body_image_off || lazy_module_defs_off {
		println('skip: CX_BODY_IMAGE=0 / CX_LAZY_MODULE_DEFS=0 keeps no body')
		return
	}
	d := mbm_dir('k1000')
	defer {
		os.rmdir_all(d) or {}
	}
	src := mbm_text(1000)
	name := 'cx-test/mbm-1000'
	first := mbm_module(name, src)
	for i in 0 .. 1000 {
		mbm_force(first, 'd${i}')
	}
	files := os.walk_ext(os.join_path(d, 'images'), '.bodies')
	assert files.len == 1, 'one kept-bodies file: ${files}'
	fsize := os.file_size(files[0])
	assert fsize > 200 * 1024, 'the file holds 1,000 records: ${fsize} bytes'
	body_image_forget()
	later := mbm_module(name, src)
	a0 := gc_thread_allocated()
	c := mbm_force(later, 'd417')
	added := gc_thread_allocated() - a0
	println('one force of a 1,000-def image (file ${fsize} B): ${added} B allocated')
	assert c.body().len == 1
	assert added <= 64 * 1024, 'one force allocated ${added} B (bar 65,536; the file is ${fsize} B)'
}

// 200 forces of a later run read their defs from their records: no text is parsed — not the
// def's head, not its body
fn test_200_kept_forces_parse_no_text() {
	if body_image_off || lazy_module_defs_off {
		println('skip: CX_BODY_IMAGE=0 / CX_LAZY_MODULE_DEFS=0 keeps no body')
		return
	}
	d := mbm_dir('k200')
	defer {
		os.rmdir_all(d) or {}
	}
	src := mbm_text(200)
	name := 'cx-test/mbm-200'
	first := mbm_module(name, src)
	mut want := []string{}
	for i in 0 .. 200 {
		want << mkd200_shape(mbm_force(first, 'd${i}'))
	}
	body_image_forget()
	later := mbm_module(name, src)
	g_force_text_parses = 0
	mut have := []string{}
	for i in 0 .. 200 {
		have << mkd200_shape(mbm_force(later, 'd${i}'))
	}
	n := g_force_text_parses
	assert n == 0, '200 kept forces parsed text ${n} time(s)'
	for i in 0 .. 200 {
		assert have[i] == want[i], 'd${i}: the def read from its record is the def its text parses to'
	}
}

// a force reads its own record and no other: the index is made without reading the mapping (a
// full file's pages were 1.0 MB of a run's peak), and a record is checked at the force that
// reads it — one damaged elsewhere in the file costs nothing until it is read, then the file
// is removed and the def comes from its text
fn test_a_force_reads_its_own_record_only() {
	if body_image_off || lazy_module_defs_off {
		println('skip: CX_BODY_IMAGE=0 / CX_LAZY_MODULE_DEFS=0 keeps no body')
		return
	}
	d := mbm_dir('own')
	defer {
		os.rmdir_all(d) or {}
	}
	src := mbm_text(50)
	name := 'cx-test/mbm-own'
	first := mbm_module(name, src)
	for i in 0 .. 50 {
		mbm_force(first, 'd${i}')
	}
	f := os.walk_ext(os.join_path(d, 'images'), '.bodies')[0]
	mut raw := os.read_file(f) or { panic(err) }
	assert raw.count('row-31-') == 1
	os.write_file(f, raw.replace('row-31-', 'row-XX-')) or { panic(err) }
	body_image_forget()
	later := mbm_module(name, src)
	g_force_text_parses = 0
	mbm_force(later, 'd30')
	mbm_force(later, 'd49')
	assert g_force_text_parses == 0, 'the other records are read as they are kept'
	c := mbm_force(later, 'd31')
	assert g_force_text_parses > 0, 'a damaged record is not used: the def comes from its text'
	assert mkd200_shape(c) == mkd200_shape(mbm_force(first, 'd31'))
	body_image_forget()
	g_force_text_parses = 0
	mbm_force(mbm_module(name, src), 'd31')
	assert g_force_text_parses == 0, 'the def is kept again, in a new file'
}

fn mkd200_shape(c &Closure) string {
	mut specs := []string{}
	for s in c.param_specs {
		specs << '${s.name}:${s.type_src}'
	}
	return '${c.params} ${specs} ${c.is_variadic} ${c.returns_type} ${c.declared_impure} ${c.is_memo} ${c.fwd_native_} ' + cx.emit_program_bin(cx.Program{
		body: c.body_[0]
	}).hex()
}
