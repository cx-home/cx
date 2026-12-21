module main

import os
import testenv

// native_win_pack_test.v — the windows group count of a built program keys a
// window of at most 8 bytes by its bytes packed in one integer (cx-private#2121,
// S4a: k-nucleotide's frequency tables hashed each of 125 M windows' bytes and
// compared it through the group's header with memcmp, ~1.1 s a table on
// box-2). The generated unit (CX_NATIVE_KEEP=1 keeps its C under the build's
// cache) counts through the helper cxn_wgc and no longer holds the old loop's
// per-window compare through the group's header; the answers equal
// CX_NATIVE=0's and the byte-hash arm's (CX_NATIVE_WIN_PACK=0), group order
// included: the [order-by $count desc] tables tie, and ties keep first
// appearance. K = 1 and 2 are the direct-table count, 3 the packed key, 10
// (past 8 bytes) the byte hash.

fn ws_dna(n int) string {
	mut x := u64(2121)
	mut b := []u8{cap: n}
	for _ in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		b << 'ACGT'[int((x >> 33) % 4)]
	}
	return b.bytestr()
}

fn ws_program() string {
	return "[?lib 'cx-stdlib/strings' as=str]
[?def tf (\$d \$k)
  [?let [= \$total [+ [- [\$str:length \$d] \$k] 1]]
        [= \$lines [?for [in \$m [\$str:windows \$d \$k]] [group-by \$m] [order-by \$count desc \$m desc]
                    [yield [\$str:format \"{} {:.3f};\" (\$m, [/ [* 100 \$count] \$total])]]]]
    [\$str:join \$lines '']]]
[?def tc (\$d \$k)
  [?let [= \$lines [?for [in \$m [\$str:windows \$d \$k]] [group-by \$m] [order-by \$count desc]
                    [yield [?str \"{\$m}={\$count};\"]]]]
    [\$str:join \$lines '']]]
[?def main (\$d)
  {a: [\$tf \$d 1], b: [\$tf \$d 2], c: [\$tc \$d 3], e: [\$tc \$d 10]}]
[\$main '${ws_dna(6000)}']
"
}

fn ws_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_windows_group_count_keys_short_windows_packed() {
	if !ws_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nwp_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'wp.cx')
	out := os.join_path(dir, 'wp')
	os.write_file(prog, ws_program()) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains('a: '), off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_KEEP=1 ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)} 2>&1')
	assert b.exit_code == 0, b.output
	cdir := os.join_path(dir, '.cache', 'cx-native')
	names := (os.ls(cdir) or { []string{} }).filter(it.ends_with('.c'))
	srcs := names.map(os.read_file(os.join_path(cdir, it)) or { '' })
	assert srcs.len > 0, 'no generated C kept under ${cdir}'
	assert srcs.any(it.contains('cxn_wgc(ctx, ')), 'no unit counts its windows through cxn_wgc'
	assert !srcs.any(it.contains('memcmp(((cxs*)(uintptr_t)gk')), 'a unit still compares each window through the group header'
	q := os.quoted_path(out)
	tr := os.execute('env CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=list ${q} 2>&1')
	assert tr.exit_code == 0, tr.output
	fell := tr.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, 'the tables left native code: ${fell}'
	on := os.execute('env CX_NATIVE_STRICT=list ${q}')
	assert on.exit_code == 0, on.output
	assert on.output.trim_space() == off.output.trim_space(), on.output
	plain := os.execute('env CX_NATIVE_WIN_PACK=0 ${q}')
	assert plain.exit_code == 0, plain.output
	assert plain.output.trim_space() == off.output.trim_space(), plain.output
}
