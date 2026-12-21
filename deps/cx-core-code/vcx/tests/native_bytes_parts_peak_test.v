module main

import os
import testenv

// native_bytes_parts_peak_test.v — https://github.com/cx-home/cx-private/issues/2119
// M1 'no second image' (the APPLES comment, issuecomment-7437067071): a [par] bytes
// map whose only use is a $bytes:concat feeding a write held the rows AND the
// concat's one image of them at once — mandelbrot at 16,000 peaked at 83 MB on box-p
// (32 MB of rows + the 32 MB image + the base) against the Go twin's 37.7. A concat
// over parts held as octets now answers a part list (the parts, not their copy) at
// or above CX_BYTES_PARTS_MIN, and a write takes the parts where they are; a
// concat of a part list is a longer part list. CX_BYTES_PARTS=0 is the arm before.
// The test-sized analogue: 16,000 rows of ~2.4 KB made by a [par] map, in the two
// program shapes the issue names — the original run.cx (write-file-bytes of
// main = concat (header, [?splice the map])) and PR 429's (write-bytes of a def's
// concat of the map, under main's concat with the header). Each built
// `cx build --native --native-only`; the part-list arm peaks >= 15 MB under the
// =0 arm — the image's share: the analogue's [par] map alone (no concat, no write)
// peaks ~66-70 MB for its 34 MB of rows, so the =0 arm minus that floor is what a
// part list can save (design-private2119f RULED (b) 07:23 ET 12-05; the map's own
// ~2x is M4's) — and both arms write the same bytes.

const nbpp_head = "[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?def row (\$y)
  [\$bytes:repeat [\$bytes:from-string-utf8 [?str \"{\$y};\"]] 400]]
"

// the original run.cx shape (cx-examples c9883dc8^)
const nbpp_orig = nbpp_head +
	"[?def main (\$size)
  [\$bytes:concat ([\$bytes:from-string-utf8 [?str \"P4\\n{\$size} {\$size}\\n\"]],
                  [?splice [?map [\$range 0 [- \$size 1]] [using [\$row _]] [par]]])]]
[?do [\$io:write-file-bytes \"/dev/stdout\" [\$main [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
"

// PR 429's shape (cx-examples 20a07616: rows is a def's concat of the map; written on a handle)
const nbpp_s5 = nbpp_head +
	"[?def rows (\$from \$to)
  [\$bytes:concat ([?splice [?map [\$range \$from [- \$to 1]] [using [\$row _]] [par]]])]]
[?def main (\$size)
  [\$bytes:concat ([\$bytes:from-string-utf8 [?str \"P4\\n{\$size} {\$size}\\n\"]], [\$rows 0 \$size])]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$out [\$io:open \"/dev/stdout\" \"w\"]]
           [= \$w [\$io:write-bytes \$out [\$main \$n]]]
       [\$io:close \$out]]
     [\$env:exit 0]]
"

fn nbpp_peak_mb(dir string, env string, out string) (f64, string) {
	ob := os.join_path(dir, 'o.bin')
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(out)} 16000 >${os.quoted_path(ob)}')}")
	if r.exit_code != 0 {
		return -1, r.output
	}
	b := os.read_file(ob) or { '' }
	for l in r.output.split_into_lines() {
		if l.contains('maximum resident set size') {
			return l.trim_space().all_before(' ').f64() / 1048576.0, b
		}
	}
	return -1, b
}

fn nbpp_shape(cx string, dir string, name string, src string) {
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	hm := 'HOME=${os.quoted_path(dir)}'
	out := os.join_path(dir, name)
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 2000")
	assert b.exit_code == 0, '${name}: --native-only build: ${b.output}'
	mut on := 1.0e9
	mut off := 1.0e9
	mut bon := ''
	mut boff := ''
	for _ in 0 .. 2 {
		p, x := nbpp_peak_mb(dir, hm, out)
		q, y := nbpp_peak_mb(dir, '${hm} CX_BYTES_PARTS=0', out)
		assert p > 0 && q > 0, '${name} runs: ${x.len} ${y.len}'
		on = if p < on { p } else { on }
		off = if q < off { q } else { off }
		bon = x
		boff = y
	}
	assert bon.len > 30000000 && bon == boff, '${name}: the arms write different bytes (${bon.len} vs ${boff.len})'
	assert bon.starts_with('P4\n16000 16000\n0;0;'), '${name}: the bytes begin ${bon[..20]}'
	println('native_bytes_parts_peak ${name}: 16,000 rows, ${bon.len} bytes: peak ${on:.1f} MB part list, ${off:.1f} MB CX_BYTES_PARTS=0')
	assert on <= off - 15.0, '${name}: the part-list arm peaks ${on:.1f} MB, the =0 arm ${off:.1f} MB (bar: 15 MB under)'
}

fn test_a_par_map_concat_that_is_written_holds_no_second_image() {
	if os.user_os() != 'macos' {
		return // /usr/bin/time -l is macOS's
	}
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} or no C compiler')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nbpp-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nbpp_shape(cx, dir, 'orig', nbpp_orig)
	nbpp_shape(cx, dir, 's5', nbpp_s5)
}
