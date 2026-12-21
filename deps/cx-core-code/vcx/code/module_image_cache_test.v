module code

import cx
import hash
import os
import time

// module_image_cache_test.v — cx-core-code#439 piece A: a bundled module's
// heads image kept on disk for a plain `cx` run (module_image_cache.v).

fn mic_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-mic-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.setenv('CX_MODULE_CACHE', d, true)
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	return d
}

fn mic_mod(name string, src string) &Module {
	return &Module{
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
}

// mic_images: every image file under D's images/ (one directory an executable)
fn mic_images(d string) []string {
	return os.walk_ext(os.join_path(d, 'images'), '.cxmi')
}

fn mic_same(name string, m &Module, want ModuleHeads) {
	assert m.libs.len == want.libs.len, '${name}: the libs'
	assert m.consts.len == want.consts.len, '${name}: the consts'
	// the heads of the defs a scope makes at their first lookup stay in the image
	assert m.def_names().len == want.heads.len, '${name}: the heads'
	for k, _ in want.heads {
		assert m.has_def(k), '${name}: head ${k}'
	}
}

fn test_the_first_load_writes_the_image_and_the_next_reads_it() {
	d := mic_dir('rw')
	defer {
		os.rmdir_all(d) or {}
	}
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or {
		assert false, '${name} is bundled'
		return
	}
	digest := module_source_digest(src)
	want := module_heads_from_image(name, src, digest, module_heads_image(name, src)) or {
		assert false, 'the image decodes: ${err}'
		return
	}
	mut a := mic_mod(name, src)
	assert module_image_cache_fill(name, src, digest, mut a), 'the first load fills from the image it writes'
	files := mic_images(d)
	assert files.len == 1, 'one heads image written: ${files}'
	mut b := mic_mod(name, src)
	assert module_image_cache_fill(name, src, digest, mut b), 'the next load reads it'
	assert mic_images(d).len == 1, 'nothing more written'
	for m in [a, b] {
		assert m.libs.len == want.libs.len, 'the libs'
		assert m.consts.len == want.consts.len, 'the consts'
		assert m.def_names().len == want.heads.len, 'the heads'
		for k, _ in want.heads {
			assert m.has_def(k), 'head ${k}'
		}
	}
}

fn test_every_bundled_module_loads_through_the_cache_as_through_the_text() {
	d := mic_dir('all')
	defer {
		os.rmdir_all(d) or {}
	}
	mut n := 0
	for name in bundled_stdlib_names() {
		src := bundled_stdlib_source(name) or { continue }
		if module_heads_image(name, src).len == 0 {
			continue
		}
		digest := module_source_digest(src)
		for _ in 0 .. 2 {
			mut m := mic_mod(name, src)
			assert module_image_cache_fill(name, src, digest, mut m), '${name}: fills'
		}
		n++
	}
	assert n > 10, 'the bundled stdlib was read (${n} modules)'
	assert mic_images(d).len == n, 'one heads image a module'
}

fn test_a_file_that_is_not_this_texts_image_is_written_again() {
	d := mic_dir('bad')
	defer {
		os.rmdir_all(d) or {}
	}
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or { return }
	digest := module_source_digest(src)
	path := module_image_cache_path(name, digest)
	assert path != ''
	os.mkdir_all(os.dir(path)) or { panic(err) }
	os.write_file(path, 'CXMI\x01 not an image') or { panic(err) }
	mut m := mic_mod(name, src)
	assert module_image_cache_fill(name, src, digest, mut m), 'a broken file fails its trailer and is written again'
	want := module_heads_from_image(name, src, digest, module_heads_image(name, src)) or {
		panic(err)
	}
	mic_same(name, m, want)
	assert module_image_cache_verified(os.read_file(path) or { '' }).len > 0, 'the file now holds a whole image'
}

// JUDGE-439 (1) row 2: a valid image cut at any length, or with a byte changed
// anywhere, never crashes a load: it fails its trailer, is written again, and
// the load answers the text's heads
fn test_a_cut_or_changed_image_never_crashes_and_answers_the_texts_heads() {
	d := mic_dir('cut')
	defer {
		os.rmdir_all(d) or {}
	}
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or { return }
	digest := module_source_digest(src)
	want := module_heads_from_image(name, src, digest, module_heads_image(name, src)) or {
		panic(err)
	}
	mut m0 := mic_mod(name, src)
	assert module_image_cache_fill(name, src, digest, mut m0)
	path := module_image_cache_path(name, digest)
	good := os.read_file(path) or { panic(err) }
	n := good.len
	mut damaged := []string{}
	for cut in [0, 4, 7, 12, 40, n / 3, n / 2, n - 9, n - 8, n - 1] {
		damaged << good[..cut]
	}
	for at in [5, 9, 30, n / 3, n / 2, n - 9, n - 3] {
		mut b := good.bytes()
		b[at] ^= 0x5a
		damaged << b.bytestr()
	}
	for i, bad in damaged {
		os.write_file(path, bad) or { panic(err) }
		mut m := mic_mod(name, src)
		assert module_image_cache_fill(name, src, digest, mut m), 'damage ${i}: the load still fills'
		mic_same('${name} damage ${i}', m, want)
		assert (os.read_file(path) or { '' }) == good, 'damage ${i}: the file is whole again'
	}
}

// JUDGE-439 (1) row 3: images/ is bounded — a write removes every other
// executable's directory untouched for module_image_cache_days, keeps a newer one
fn test_a_write_prunes_the_image_directories_of_old_executables() {
	d := mic_dir('prune')
	defer {
		os.rmdir_all(d) or {}
	}
	root := os.join_path(d, 'images')
	old := os.join_path(root, 'old-exe')
	recent := os.join_path(root, 'recent-exe')
	for dir in [old, recent] {
		os.mkdir_all(dir) or { panic(err) }
		os.write_file(os.join_path(dir, 'x.cxmi'), 'x') or { panic(err) }
	}
	t := time.now().unix() - i64(module_image_cache_days + 1) * 86400
	os.utime(old, t, t) or { panic(err) }
	g_module_image_cache_pruned = false
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or { return }
	mut m := mic_mod(name, src)
	assert module_image_cache_fill(name, src, module_source_digest(src), mut m), 'the write'
	assert !os.exists(old), 'a directory untouched for ${module_image_cache_days + 1} days is removed'
	assert os.exists(recent), 'a newer one stays'
	assert os.exists(os.dir(module_image_cache_path(name, module_source_digest(src)))), 'its own stays'
}

fn test_the_switch_off_reads_and_writes_nothing() {
	d := mic_dir('off')
	defer {
		os.rmdir_all(d) or {}
		os.unsetenv('CX_MODULE_IMAGE_CACHE')
	}
	os.setenv('CX_MODULE_IMAGE_CACHE', '0', true)
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or { return }
	mut m := mic_mod(name, src)
	assert !module_image_cache_fill(name, src, module_source_digest(src), mut m)
	assert mic_images(d).len == 0, 'no image written'
}

// https://github.com/cx-home/cx-core-code/issues/439: a process with no home
// (no HOME, no XDG_CACHE_HOME, no CX_MODULE_CACHE — a hermetic step's cleared
// environment) has no user cache directory: os.cache_dir() answers the
// relative '.cache', and an image written there is a file in the working
// directory of whoever runs cx (flow's hermetic-run then answers
// reason=:output-undeclared: TRAIN 517's flow corpus, flow-190 / 199 / 203).
// The image cache reads and writes nothing then.
fn test_a_process_with_no_home_writes_no_image_into_its_working_directory() {
	d := os.join_path(os.temp_dir(), 'cx-mic-nohome-${os.getpid()}')
	os.mkdir_all(d) or { panic(err) }
	wd := os.getwd()
	home := os.getenv('HOME')
	xdg := os.getenv('XDG_CACHE_HOME')
	mc := os.getenv('CX_MODULE_CACHE')
	defer {
		os.chdir(wd) or {}
		os.setenv('HOME', home, true)
		if xdg != '' {
			os.setenv('XDG_CACHE_HOME', xdg, true)
		}
		if mc != '' {
			os.setenv('CX_MODULE_CACHE', mc, true)
		}
		os.rmdir_all(d) or {}
	}
	os.chdir(d) or { panic(err) }
	os.unsetenv('HOME')
	os.unsetenv('XDG_CACHE_HOME')
	os.unsetenv('CX_MODULE_CACHE')
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	name := 'cx-stdlib/map'
	src := bundled_stdlib_source(name) or { return }
	mut m := mic_mod(name, src)
	filled := module_image_cache_fill(name, src, module_source_digest(src), mut m)
	left := os.ls(d) or { []string{} }
	assert left.len == 0, 'the run left ${left} in its working directory'
	assert !filled, 'an image was read with no cache directory'
	assert module_image_cache_exe_dir() == '', 'the image directory with no home is "${module_image_cache_exe_dir()}"'
}

fn mco_none(m &Module) bool {
	if _ := module_const_order_cached(m) {
		return false
	}
	return true
}

// the sorted const order is kept beside the cached image (cx-core-code#439):
// read back as written; a damaged file, or one that does not name each const
// once, is not used (the first const pass then sorts and writes it again)
fn test_the_const_order_kept_beside_the_image_reads_back_and_a_bad_file_is_not_used() {
	d := mic_dir('order')
	f := os.join_path(d, 'm.cxmi.order')
	mut m := &Module{
		name:             'cx-test/order'
		consts:           {
			'c--alpha-one': cx.ConstNode{}
			'c--beta-two':  cx.ConstNode{}
			'c--gamma-3':   cx.ConstNode{}
		}
		const_order_file: f
	}
	assert mco_none(m), 'no file: the caller sorts'
	want := ['c--gamma-3', 'c--alpha-one', 'c--beta-two']
	module_image_cache_write(f, want.join('\n').bytes())
	got := module_const_order_cached(m) or { panic('the written order reads back') }
	assert got == want
	mut raw := os.read_bytes(f) or { panic(err) }
	raw[2] ^= 0x20
	os.write_file(f, raw.bytestr()) or { panic(err) }
	assert mco_none(m), 'a damaged file fails its trailer'
	module_image_cache_write(f, ['c--gamma-3', 'c--alpha-one', 'c--alpha-one'].join('\n').bytes())
	assert mco_none(m), 'a const named twice (one missing) is not an order'
	module_image_cache_write(f, ['c--gamma-3', 'c--alpha-one'].join('\n').bytes())
	assert mco_none(m), 'a const missing is not an order'
	m.const_order_file = ''
	assert mco_none(m), 'no cache: no file'
	os.rmdir_all(d) or {}
}

const mck_name = 'cx-stdlib/zz-const-kept-439'

const mck_text = '[?def table-build scope=private pure [returns map] ()
  {all: [adapters [adapter kind=http call=\'request\' [verb a]] [adapter kind=db]], words: {a: true, b: true}, n: 3}]
[?const table [\$table-build]]
[?const plain 7]
[?def kinds scope=public pure [returns int] () [?let [= \$all [\$map-get \$table "all"]] [+ [+ [\$count \$all/adapter] [\$map-get \$table "n"]] \$plain]]]
'

fn mck_eval(src string, mut env MatchEnv) cx.Node {
	prog := cx.parse_program(src) or { panic('parse ${src}: ${err}') }
	return eval(prog.body, mut env) or { panic('eval ${src}: ${err.msg()}') }
}

// const values kept beside the cached image (cx-core-code#439): an element
// table and a map of words are data a record holds whole and read back the
// same; a function is not; the file reads back as written, and a damaged one
// is not used (its consts are evaluated)
fn test_const_values_kept_beside_the_image_read_back_and_refuse_what_is_not_data() {
	d := mic_dir('kept')
	defer {
		os.rmdir_all(d) or {}
	}
	mut env := new_env()
	v :=
		mck_eval("{all: [adapters [adapter kind=http call='request' [verb a]] [adapter kind=db]], words: {a: true}, n: 3}", mut env)
	assert const_image_data(v, 0), 'an element table is data'
	img := cx.emit_node_bin(v)
	back := cx.node_from_bin(img) or { panic(err) }
	assert render_canonical(back) == render_canonical(v), 'it reads back the same'
	assert !const_image_data(mck_eval('{f: [?fn (\$x) \$x]}', mut env), 0), 'a function is not data'
	f := os.join_path(d, 'm.cxmi.consts')
	m := &Module{
		name:             'cx-test/kept'
		const_order_file: os.join_path(d, 'm.cxmi.order')
	}
	assert const_image_file(m) == f
	mut recs := const_fold_record_bytes('cx-test/kept', 'table', '[\$table-build]', img)
	recs << const_fold_record_bytes('cx-test/kept', 'clock', '[\$time:now]', []u8{})
	module_image_cache_write(f, recs)
	got := const_image_load(f)
	assert got.len == 2
	t := got[const_fold_key('cx-test/kept', 'table')] or { panic('the table record reads back') }
	assert t.source == '[\$table-build]' && t.image == img
	c := got[const_fold_key('cx-test/kept', 'clock')] or { panic('the no-value record reads back') }
	assert c.image.len == 0
	mut raw := os.read_bytes(f) or { panic(err) }
	raw[6] ^= 0x20
	os.write_file(f, raw.bytestr()) or { panic(err) }
	assert const_image_load(f).len == 0, 'a damaged file fails its trailer'
	assert const_image_file(&Module{
		name: 'cx-test/kept'
	}) == '', 'no cached image: nothing kept'
}

// a bundled module filled from its cached image keeps its pure consts' values
// beside the image at their first pass, the element table among them
fn test_a_bundled_modules_first_const_pass_writes_its_kept_values() {
	if lazy_module_defs_off || const_image_off {
		println('skip: CX_LAZY_MODULE_DEFS=0 or CX_CONST_IMAGE=0 keeps no image')
		return
	}
	d := mic_dir('keptrun')
	defer {
		os.rmdir_all(d) or {}
	}
	if mck_name !in g_product_source_names {
		register_bundled_source(mck_name, mck_text) or { panic(err) }
	}
	mut env := new_env()
	mck_eval("[?lib '${mck_name}' as=z]", mut env)
	got := render_canonical(mck_eval('[\$z:kinds]', mut env))
	assert got.contains('12'), got
	files := os.walk_ext(os.join_path(d, 'images'), '.consts')
	assert files.len == 1, 'one kept-values file: ${files}'
	recs := const_image_load(files[0])
	t := recs[const_fold_key(mck_name, 'table')] or { panic('the table is kept: ${recs.keys()}') }
	assert t.image.len > 0
	kept := cx.node_from_bin(t.image) or { panic(err) }
	assert render_canonical(kept).contains('adapter'), render_canonical(kept)
	p := recs[const_fold_key(mck_name, 'plain')] or { panic('the literal is kept') }
	assert p.image.len > 0
	if !body_image_off {
		bfiles := os.walk_ext(os.join_path(d, 'images'), '.bodies')
		assert bfiles.len == 1, 'one kept-bodies file: ${bfiles}'
		mut bi := body_image_read(bfiles[0])
		assert bi.has('kinds') && bi.has('table-build'), 'the forced bodies are kept: ${bi.idx.len} record(s)'
	}
}

// def bodies kept parsed beside the cached image (cx-core-code#439): a kept
// def is the one its text parses to; a cut record or a writer's file reads none
fn test_a_def_body_kept_beside_the_image_decodes_as_its_text_parses() {
	if body_image_off {
		println('skip: CX_BODY_IMAGE=0 keeps no body')
		return
	}
	d := mic_dir('bodies')
	defer {
		os.rmdir_all(d) or {}
	}
	m := &Module{
		name:             'cx-test/bodies'
		const_order_file: os.join_path(d, 'm.cxmi.order')
	}
	f := module_body_image_path(m)
	assert f == os.join_path(d, 'm.cxmi.bodies')
	def := cx.parse_def('[?def sum3 () [?let [= \$a [+ 1 2]] [?str "{\$a}-{\$a}"]]]') or {
		panic(err)
	}
	prog := code_parse_program_foreign(def.body) or { panic(err) }
	if _ := module_def_kept(m, 'sum3') {
		assert false, 'nothing is kept before the first force'
	}
	module_def_body_keep(m, def, prog, '', '')
	assert os.exists(f)
	body_image_forget()
	got := module_def_kept(m, 'sum3') or { panic('the kept def reads back from the file') }
	assert cx.emit_program_bin(got.prog) == cx.emit_program_bin(prog)
	assert got.def.name == 'sum3' && got.def.body == ''
	raw := os.read_bytes(f) or { panic(err) }
	os.write_file(f, raw[..raw.len - 3].bytestr()) or { panic(err) }
	body_image_forget()
	if _ := module_def_kept(m, 'sum3') {
		assert false, 'a cut record reads none'
	}
	assert !os.exists(f), 'a file with a cut record is removed, to be written anew'
	// a file of the three-part records an older build wrote (no command
	// addresses) reads none and is removed (cx-core-code#456)
	mut old := []u8{}
	cf_bytes(mut old, 'sum3'.bytes())
	cf_bytes(mut old, '[?def sum3 () '.bytes())
	cf_bytes(mut old, cx.emit_program_bin(prog))
	oh := hash.sum64(old, module_image_cache_seed)
	for i in 0 .. 8 {
		old << u8(oh >> (8 * i))
	}
	os.write_file(f, old.bytestr()) or { panic(err) }
	body_image_forget()
	if _ := module_def_kept(m, 'sum3') {
		assert false, "an older build's record reads none"
	}
	assert !os.exists(f), "a file of an older build's records is removed, to be written anew"
	assert module_body_image_path(&Module{
		name:             './w.cx'
		const_order_file: os.join_path(d, 'w.cxmi.order')
	}) == '', "a writer's file keeps no body"
}

// every bundled def's head reads to the DefNode its whole text does
fn test_every_bundled_defs_head_text_reads_as_the_whole_text() {
	mut n := 0
	for name in bundled_stdlib_names() {
		src := bundled_stdlib_source(name) or { continue }
		for dd in module_scan_named(src, name) or { continue } {
			if dd.kind != .def {
				continue
			}
			w := cx.parse_def(dd.text) or { continue }
			h := def_of_head(dd.text[..w.body_start]) or {
				assert false, '${name}:${w.name}: the head text does not parse alone'
				continue
			}
			want := cx.DefNode{
				...w
				body:     ''
				source:   none
				body_end: 0
				loc:      none
			}
			have := cx.DefNode{
				...h
				loc: none
			}
			assert '${have}' == '${want}', '${name}:${w.name}'
			n++
		}
	}
	assert n > 300, '${n} defs read'
}

// a def of module NAME with text SRC as a later run of this executable meets
// it: a heads-only module filled from its cached image, nothing forced
fn mkd_module(name string, src string) &Module {
	mut m := mic_mod(name, src)
	m.const_order_file = module_image_cache_path(name, m.scope_key) + '.order'
	d := cx.parse_def_head(src) or { panic(err) }
	m.heads[d.name] = module_def_head(m, d, 0, true)
	return m
}

fn mkd_force(m &Module, name string) &Closure {
	mut l := &LazyDef{
		mod:  m
		name: name
		ds:   &Scope{}
	}
	return l.force()
}

fn mkd_shape(c &Closure) string {
	mut specs := []string{}
	for s in c.param_specs {
		specs << '${s.name}:${s.type_src}'
	}
	return '${c.params} ${specs} ${c.is_variadic} ${c.returns_type} ${c.declared_impure} ${c.is_memo} ${c.fwd_native_} ' + cx.emit_program_bin(cx.Program{
		body: c.body_[0]
	}).hex()
}

// cx-core-code#456: a forced def whose record is kept beside its module's
// image is read from the record — its text (a page of the binary's embedded
// module text) is not read again
fn test_a_kept_def_is_forced_without_reading_its_text() {
	if body_image_off {
		println('skip: CX_BODY_IMAGE=0 keeps no body')
		return
	}
	d := mic_dir('keptdef')
	defer {
		os.rmdir_all(d) or {}
	}
	src := '[?def sum3 scope=private pure [returns string] (\$a::int \$b \$c)\n  [?let [= \$t [+ \$a 2]] [?str "{\$t}-{\$b}"]]]'
	m := mkd_module('cx-test/keptdef', src)
	first := mkd_shape(mkd_force(m, 'sum3'))
	body_image_forget()
	g_def_text_reads = 0
	g_br_probe = true
	second := mkd_shape(mkd_force(mkd_module('cx-test/keptdef', src), 'sum3'))
	g_br_probe = false
	assert g_def_text_reads == 0, 'the forced def was parsed from its text ${g_def_text_reads} time(s)'
	assert second == first, 'the def read from its record is the def its text parses to'
}

// cx-core-code#456 (L7): a forced command's record keeps its two addresses —
// src_addr, the trust key (Tier-1 address of the def's raw text), and
// code_addr (Tier-2) — so a command kept beside its module's image is forced
// without reading its text, and answers the addresses its text answers
fn test_a_kept_command_is_forced_without_reading_its_text() {
	if body_image_off {
		println('skip: CX_BODY_IMAGE=0 keeps no body')
		return
	}
	d := mic_dir('keptcmd')
	defer {
		os.rmdir_all(d) or {}
	}
	src := '[?def stamp scope=public impure [effects [clock]] [returns int] (\$n::int)\n  [+ \$n 1]]'
	n := 'cx-test/keptcmd'
	first := mkd_force(mkd_module(n, src), 'stamp')
	assert !isnil(first.cmd_meta) && first.cmd_meta.src_addr != '', 'the command forced from its text has its metadata'
	body_image_forget()
	g_def_text_reads = 0
	g_br_probe = true
	second := mkd_force(mkd_module(n, src), 'stamp')
	g_br_probe = false
	assert g_def_text_reads == 0, 'the forced command was parsed from its text ${g_def_text_reads} time(s)'
	assert mkd_shape(second) == mkd_shape(first), 'the command read from its record is the command its text parses to'
	assert !isnil(second.cmd_meta), 'the command read from its record has its metadata'
	assert second.cmd_meta.src_addr == first.cmd_meta.src_addr, 'src_addr (the trust key): ${second.cmd_meta.src_addr} / ${first.cmd_meta.src_addr}'
	assert second.cmd_meta.code_addr == first.cmd_meta.code_addr, 'code_addr: ${second.cmd_meta.code_addr} / ${first.cmd_meta.code_addr}'
	assert second.cmd_meta.effects_items.len == first.cmd_meta.effects_items.len, 'effects from the head'
	// the trust key follows the text: a changed command never answers the old key
	body_image_forget()
	changed := mkd_force(mkd_module(n, src.replace('1]]', '2]]')), 'stamp')
	assert changed.cmd_meta.src_addr != first.cmd_meta.src_addr, 'a changed command text answered the old trust key'
}

// the stale check: a module text that changed in one def — its body or its
// head — never answers the record of the text before
fn test_a_changed_def_never_answers_the_record_of_the_text_before() {
	if body_image_off {
		println('skip: CX_BODY_IMAGE=0 keeps no body')
		return
	}
	d := mic_dir('staledef')
	defer {
		os.rmdir_all(d) or {}
	}
	n := 'cx-test/staledef'
	old := mkd_shape(mkd_force(mkd_module(n, '[?def f (\$a) [+ \$a 1]]'), 'f'))
	body_image_forget()
	new_body := mkd_force(mkd_module(n, '[?def f (\$a) [+ \$a 7]]'), 'f')
	assert mkd_shape(new_body) != old, 'the changed body runs'
	body_image_forget()
	new_head := mkd_force(mkd_module(n, '[?def f (\$z) [+ \$a 1]]'), 'f')
	assert new_head.params == ['z'], 'the changed head is read: ${new_head.params}'
}
