module main

import os
import code

// payload_modules_read_test.v — cx-private#1934 (start-up memory): a built
// executable reads its payload once and its modules' texts are that read's
// bytes. read_modules copied every module text out of the payload it had just
// read (bytestr), so each start of n-body's executable held its six stdlib
// modules' 128 KB twice before a line ran.

fn test_read_modules_answers_the_payload_bytes_without_a_copy() {
	text := 'padding '.repeat(125_000)
	b := build_modules_bytes({
		'cx-stdlib/a': text
		'./m.cx':      text + 'm'
	})
	a0 := gc_thread_allocated()
	m := read_modules(b) or { panic('the payload modules do not decode') }
	a1 := gc_thread_allocated()
	assert m.len == 2
	assert m['cx-stdlib/a'] == text
	assert m['./m.cx'] == text + 'm'
	assert a1 - a0 < 64 * 1024, 'read_modules allocated ${a1 - a0} bytes for ${b.len} payload bytes'
}

fn test_read_modules_still_refuses_a_cut_payload() {
	b := build_modules_bytes({
		'./m.cx': 'abc'
	})
	for cut in [b[..b.len - 1], b[..3]] {
		if m := read_modules(cut) {
			assert false, 'a cut payload decoded to ${m}'
		}
	}
}

// cx-private#2068: a built executable's payload is its file's own bytes, not a
// heap read — the program text, its image, its record and every module text
// are views of the mapped file, so reading a payload of ~1.3 MB allocates no
// more than its small decode tables (the start-up's first collection goal is
// about 1 MB: n-body's payload alone took a sixth of it)
fn test_embedded_program_maps_the_payload_without_a_heap_copy() {
	text := 'padding '.repeat(125_000)
	img := 'image '.repeat(20_000)
	obytes := build_modules_bytes({
		'cx-stdlib/a':           text
		'./m.cx':                text + 'm'
		code.payload_image_key:  img
	})
	src := '[?lib \'cx-stdlib/a\'] [?do 1]'
	mut exe := []u8{len: 40_000, init: u8(index % 251)}
	exe << build_payload_bytes(src, '--allow-read\x00--allow-clock', 'program p.cx\n', obytes)
	path := os.join_path(os.temp_dir(), 'cx-payload-map-${os.getpid()}')
	os.write_file_array(path, exe) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	a0 := gc_thread_allocated()
	ep := embedded_program_at(path) or { panic('the payload does not decode') }
	a1 := gc_thread_allocated()
	assert ep.source == src
	assert ep.flags == ['--allow-read', '--allow-clock']
	assert ep.record == 'program p.cx\n'
	assert ep.modules.len == 2
	assert ep.modules['cx-stdlib/a'] == text
	assert ep.modules['./m.cx'] == text + 'm'
	assert ep.image.bytestr() == img
	assert a1 - a0 < 64 * 1024, 'embedded_program_at allocated ${a1 - a0} bytes for ${exe.len} file bytes'
}
