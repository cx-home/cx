module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// bytes_concat_memory_test.v — cx-examples#249 (mandelbrot): a bytes value's
// one in-memory form is its image, `0x` + two hex digits a byte (bytes.md,
// cx-core-code#77). [$bytes:concat PARTS] decoded every part to its octets,
// copied them into one octet buffer and imaged that, and
// [$io:append-file-bytes] / [$io:write-file-bytes] decoded a value's whole
// image before writing it: mandelbrot 16,000 does both for each block of 1,024
// rows. Concatenating 48 parts of 1 MB (one part value, so the parts hold 2 MB
// of image) peaked at 349 MB resident on cx-core-code 2541912b (366,000,000 B),
// 205 MB with the change; the budget sits between. The concat now
// writes the answer's image straight from the parts' images, and a write
// decodes the image a chunk at a time; each program runs as a child and the
// kernel's record of the largest resident set a waited-for child reached
// (getrusage RUSAGE_CHILDREN) is its peak, as in single_reader_memory_test.v.
// The answers are the octet path's: a string part, an upper-case image, an
// empty part.
const concat_parts = 48

const concat_budget_bytes = i64(280_000_000)

fn concat_program(tail string) string {
	return '[?lib \x27cx-stdlib/bytes\x27 as=bytes] [?lib \x27cx-stdlib/io\x27 as=io] [?let [= \$p [\$bytes:repeat [\$bytes:from-hex "a5"] 1048576]] [= \$all [\$bytes:concat [?to-array [?for [in \$i [\$range 1 ${concat_parts}]] [yield \$p]]]]] ${tail}]'
}

fn run_cx(cx string, prog string) string {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e ${prog} failed: ${res.output}'
	return res.output.trim_space()
}

fn test_bytes_concat_and_writes_hold_the_image_once() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_bcat_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	n := concat_parts * 1048576
	assert run_cx(cx, concat_program('[\$bytes:length \$all]')) == '${n}'
	app := os.join_path(dir, 'app.bin')
	run_cx(cx, concat_program('[\$io:append-file-bytes "${app}" \$all]'))
	run_cx(cx, concat_program('[\$io:append-file-bytes "${app}" [\$bytes:from-hex "0f"]]'))
	wr := os.join_path(dir, 'wr.bin')
	run_cx(cx, concat_program('[\$io:write-file-bytes "${wr}" \$all]'))
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < concat_budget_bytes, 'a concat of ${concat_parts} parts of 1 MB peaked at ${peak} B resident (budget ${concat_budget_bytes} B; cx ${cx})'
	a := os.read_bytes(app) or { panic(err) }
	assert a.len == n + 1
	assert a[0] == 0xa5 && a[n - 1] == 0xa5 && a[n] == 0x0f
	assert a[..n].all(it == 0xa5)
	w := os.read_bytes(wr) or { panic(err) }
	assert w.len == n && w.all(it == 0xa5)
}

fn test_bytes_concat_answers_as_the_octets_do() {
	cx := testenv.cx_bin()
	prog := '[?lib \x27cx-stdlib/bytes\x27 as=bytes] ([\$bytes:to-hex [\$bytes:concat ([\$bytes:from-hex "41ff"], [\$bytes:from-hex ""], 0xA0b1::bytes)]], [\$bytes:to-hex [\$bytes:concat ([\$bytes:from-hex "41"], "ab")]], [\$bytes:length [\$bytes:concat ()]], [\$string [\$bytes:concat (0xA0B1::bytes,)]])'
	assert run_cx(cx, prog) == "('41ffa0b1', '416162', 0, '0xa0b1')"
}
