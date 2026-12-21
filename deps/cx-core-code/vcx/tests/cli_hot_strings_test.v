// cli_hot_strings_test.v — https://github.com/cx-home/cx-examples/issues/249:
// the string literals the cli reads at a run's start lie together in its
// __TEXT,__cstring.
//
// A run reads few of the cli's 1.3 MB of string literals — `cx --version` 779
// of them (12 KB), an interpreted mandelbrot 1,438 (26 KB): map keys hashed at
// start-up, builtin and directive names — and the linker laid every literal
// out where the generated C first names it, so the read ones lay on 57 and 64
// of the section's 80 16 KB pages: about 1 MB of every run's resident set
// (box-2 arm64, core 943a430b, scripts/cli_order/strings_trace.c), in a
// mandelbrot 16000 peak of 15.72 MB against a bar of 14.06 MB ('peak memory
// within 5 %' of Python 3.12's 13.39). vcx/cli.strings.c (`make cli-strings`)
// names them in one function whose object the cli's link takes ahead of the
// generated C's (CLI_LAYOUT_CFLAGS).
//
// The row reads the tree's list and the cli linked with it (vcx/target/cx,
// never cx-dev: the layout flags are the cli rule's). Mach-O only.
module main

import os
import testenv

// hot_literals answers the literals vcx/cli.strings.c names, its X("…") lines
// decoded (every byte outside the plain set is a three-digit octal escape)
fn hot_literals(path string) [][]u8 {
	mut out := [][]u8{}
	for line in os.read_lines(path) or { panic(err) } {
		if !line.starts_with('X("') || !line.ends_with('")') {
			continue
		}
		body := line[3..line.len - 2]
		mut b := []u8{cap: body.len}
		mut i := 0
		for i < body.len {
			if body[i] == `\\` {
				b << u8((int(body[i + 1] - `0`) << 6) | (int(body[i + 2] - `0`) << 3) | int(body[i + 3] - `0`))
				i += 4
			} else {
				b << body[i]
				i++
			}
		}
		out << b
	}
	return out
}

// cstring_section answers the bytes of the binary's __TEXT,__cstring (otool -l
// names its file offset and size)
fn cstring_section(bin string) []u8 {
	r := os.execute('otool -l ${os.quoted_path(bin)}')
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	for k, l in lines {
		if l.trim_space() == 'sectname __cstring' {
			mut size := u64(0)
			mut off := u64(0)
			for j in k + 1 .. k + 8 {
				w := lines[j].trim_space().split(' ')
				if w[0] == 'size' {
					size = w[1].u64()
				} else if w[0] == 'offset' {
					off = w[1].u64()
				}
			}
			all := os.read_bytes(bin) or { panic(err) }
			return all[int(off)..int(off + size)]
		}
	}
	return []u8{}
}

fn test_the_literals_a_run_reads_lie_together_in_the_cli_s_string_section() {
	$if !macos {
		println('skip: the layout is ld64\'s')
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	if !os.exists(os.join_path(vcx, 'cli.order')) {
		println('skip: no ${vcx}/cli.order (a cx outside its tree)')
		return
	}
	list := os.join_path(vcx, 'cli.strings.c')
	assert os.exists(list), 'no vcx/cli.strings.c: the cli\'s link names no hot literals, and the literals a run reads lie where the generated C first names them — one 16 KB page each across the 1.3 MB of __cstring'
	hot := hot_literals(list)
	assert hot.len > 500, 'vcx/cli.strings.c names ${hot.len} literals'
	// the cli itself: testenv.cx_bin() answers cx-dev where one is built, and
	// only the cli's link (vcx/Makefile's cli rule) takes the layout flags
	cli := os.join_path(vcx, 'target', 'cx')
	if !os.is_file(cli) {
		println('skip: no ${cli} (the layout is the cli\'s link; cx-dev has none)')
		return
	}
	sec := cstring_section(cli).bytestr()
	assert sec.len > 0, 'no __TEXT,__cstring in ${cli}'
	mut total := 0
	for h in hot {
		total += h.len + 1
	}
	// together: from the first of them to the last, the list's own bytes and
	// two more pages (literals the cli no longer has leave no gap, a
	// neighbour's alignment may). Where in the section the run lies is the
	// link's (the objects ahead of the list's bring their own literals).
	bound := total + 2 * 16384
	mut lo := sec.len
	mut hi := 0
	mut gone := 0
	for h in hot {
		s := h.bytestr()
		at := if sec.starts_with(s + '\0') { 0 } else { sec.index('\0' + s + '\0') or { -1 } }
		if at < 0 {
			gone++
			continue
		}
		if at < lo {
			lo = at
		}
		if at > hi {
			hi = at
		}
	}
	assert hi - lo <= bound, 'the ${hot.len} literals vcx/cli.strings.c names lie across ${hi - lo} bytes of the cli\'s __cstring (${sec.len} bytes; from ${lo} to ${hi}), more than their own ${total} bytes and two pages: the list\'s object is not in the cli\'s link ahead of the generated C\'s (CLI_LAYOUT_CFLAGS)'
	assert gone * 10 < hot.len, '${gone} of the ${hot.len} literals vcx/cli.strings.c names are not in the cli: run `make cli-strings`'
}

fn test_the_trainer_runs_the_native_tier_off() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	mk := os.join_path(vcx, 'Makefile')
	if !os.exists(os.join_path(vcx, 'cli.order')) || !os.exists(mk) {
		println('skip: a cx outside its tree')
		return
	}
	src := os.read_file(mk) or { panic(err) }
	assert src.contains('\ncli-strings:'), 'vcx/Makefile has no cli-strings target: cli.strings.c cannot be regenerated'
	assert src.contains('CX_NATIVE=0 DYLD_INSERT_LIBRARIES='), 'make cli-strings does not train with the run-time native tier off'
	for prog in ['mandelbrot.run.cx', 'fannkuch-redux.run.cx', 'binary-trees.run.cx'] {
		assert src.contains(prog), 'make cli-strings does not train on ${prog}'
	}
}

// span_of answers where in sec the literals of hot lie: from the first to the
// last, and how many are not in it at all
fn span_of(sec string, hot [][]u8) (int, int, int) {
	mut lo := sec.len
	mut hi := 0
	mut gone := 0
	for h in hot {
		s := h.bytestr()
		at := if sec.starts_with(s + '\0') { 0 } else { sec.index('\0' + s + '\0') or { -1 } }
		if at < 0 {
			gone++
			continue
		}
		if at < lo {
			lo = at
		}
		if at > hi {
			hi = at
		}
	}
	return lo, hi, gone
}

// https://github.com/cx-home/cx-core-code/issues/320: ld keeps ONE copy of a
// literal two objects share, and it is the copy whose place is the more
// strictly aligned (the earlier object's only on a tie). A static library
// whose __cstring is 16-aligned (Homebrew's libsqlite3.a on box-d3:
// 'col', 'month', '<', 'max' … at 16-, 8- and 4-byte places) took 29 of the
// list's literals to the end of the cli's section, 1.2 MB from the rest. The
// list's object must win every tie-break: each of its literals 16-aligned.
// The rival here is that library in small: 64 KB of its own text, then some
// of the list's literals, each at a 16-byte place.
fn test_the_list_keeps_its_literals_against_a_16_aligned_rival() {
	$if !macos {
		println('skip: the layout is ld64\'s')
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	list := os.join_path(vcx, 'cli.strings.c')
	if !os.exists(list) {
		println('skip: no ${list} (a cx outside its tree)')
		return
	}
	hot := hot_literals(list)
	mut rival := []string{}
	for h in hot {
		if h.len >= 2 && h.all(it.is_letter() || it.is_digit() || it == `-` || it == `_`) {
			rival << h.bytestr()
		}
		if rival.len == 24 {
			break
		}
	}
	assert rival.len == 24, 'vcx/cli.strings.c names fewer than 24 plain literals'
	dir := os.join_path(os.vtmp_dir(), 'cli_hot_strings_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut src := ['__asm__(".section __TEXT,__cstring,cstring_literals\\n.p2align 4\\n.space 65536, 0x41\\n.byte 0");']
	for r in rival {
		src << '__asm__(".p2align 4\\n.asciz \\"${r}\\"");'
	}
	os.write_file(os.join_path(dir, 'rival.c'), src.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'main.c'), 'int main(void) { return 0; }\n') or { panic(err) }
	q := os.quoted_path
	// the cli's own compile of the list (vcx/Makefile CLI_STRINGS_OBJ), its
	// object ahead of the rest as in the cli's link
	for cmd in [
		'cc -O2 -c ${q(list)} -o ${q(dir + '/hot.o')}',
		'cc -O2 -c ${q(dir + '/rival.c')} -o ${q(dir + '/rival.o')}',
		'cc -O2 -c ${q(dir + '/main.c')} -o ${q(dir + '/main.o')}',
		'cc -o ${q(dir + '/bin')} ${q(dir + '/hot.o')} ${q(dir + '/rival.o')} ${q(dir + '/main.o')}',
	] {
		r := os.execute(cmd)
		assert r.exit_code == 0, '${cmd}: ${r.output}'
	}
	sec := cstring_section(os.join_path(dir, 'bin')).bytestr()
	assert sec.len > 65536, 'no rival text in the linked __cstring (${sec.len} bytes)'
	mut total := 0
	for h in hot {
		total += h.len + 1
	}
	bound := total + 2 * 16384
	lo, hi, gone := span_of(sec, hot)
	mut lost := []string{}
	for r in rival {
		at := sec.index('\0' + r + '\0') or { -1 }
		if at >= 65536 {
			lost << r
		}
	}
	assert gone == 0, '${gone} of the list\'s literals are not in the link'
	assert hi - lo <= bound, 'the list\'s ${hot.len} literals lie across ${hi - lo} bytes (bound ${bound}): a 16-aligned rival took ${lost.len} of ${rival.len} (${lost#[..6]} …) — the list\'s object loses ld\'s tie-break (its literals are not each 16-aligned)'
}
