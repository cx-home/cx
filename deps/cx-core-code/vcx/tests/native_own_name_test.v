module main

import os
import testenv

// native_own_name_test.v — a NAME holding a bigint is handed to its last
// operation in the round (https://github.com/cx-home/cx-private/issues/2052,
// pi-digits). The owned limb lane (native_bop_host_test) built in place only
// over a kid that is itself a fresh `+ - *` answer; a name was never owned,
// so pi-digits' `[= $den [* $den $odd]]` and `[= $num [* $num $k]]` made a
// new limb array every term while the old one went to the collector, and
// `[* 2 $num]` / `[* $den $d]` left their buffers behind once `+` / `-` had
// built in the other operand's: ~4.5 GB of limb arrays at 10,000 digits,
// 12,914 collections, ~60 % of the OUT's 2.35 s (box-2, TRAIN 209 OUT), where
// Go's denom.Mul(denom, y2) writes in place. A loop name or a [?let] name
// whose every value is the round's own fresh number and that is read only by
// arithmetic, comparisons, [$idiv] and [continue] is owned at its last read
// in the round (no read after it on any path); a loop name is copied once at
// the loop's entry, so the caller's value is never written. The answer is
// the walker's, the run stays native, the generated C carries the owned
// names' mark, and the collector runs far less often than before.

const native_own_name_program = "[?lib 'cx-stdlib/strings' as=str]
[?def digits (\$n)
  [?loop [= \$k 0] [= \$acc [cast 0 :bigint]] [= \$den [cast 1 :bigint]] [= \$num [cast 1 :bigint]] [= \$out '']
    [?if [= [\$str:length \$out] \$n]
      [then [break \$out]]
      [else [?let [= \$k [+ \$k 1]]
                  [= \$odd [+ [* 2 \$k] 1]]
                  [= \$acc [* [+ \$acc [* 2 \$num]] \$odd]]
                  [= \$den [* \$den \$odd]]
                  [= \$num [* \$num \$k]]
                  [= \$d [?if [> \$num \$acc] [then -1] [else [\$idiv [+ [* 3 \$num] \$acc] \$den]]]]
              [?if [or [< \$d 0] [!= \$d [\$idiv [+ [* 4 \$num] \$acc] \$den]]]
                [then [continue \$k \$acc \$den \$num \$out]]
                [else [continue \$k [* [- \$acc [* \$den \$d]] 10] \$den [* \$num 10] [\$concat \$out [\$string \$d]]]]]]]]]]
[?def main (\$n) [\$digits \$n]]
[?for [in \$k (1, 1, 1, 1500)] [yield [\$main \$k]]]
"

// a loop name whose init is a value read after the loop ($start: the loop's
// own copy is written, never $start), a name aliased by a [?let] ($w), and a
// let name read twice by one operation ([* $y $y]): $start must print as
// it was made and every answer must be the walker's
const native_own_name_guard_program = "[?def grow (\$n)
  [?let [= \$start [* [cast 6366805760909027 :bigint] [cast 1000000000000000000 :bigint]]]
        [= \$r [?loop [= \$i 0] [= \$v \$start]
                 [?if [= \$i \$n] [then [break \$v]]
                   [else [continue [+ \$i 1] [+ [* \$v 3] 1]]]]]]
        [= \$q [?loop [= \$i 0] [= \$v \$start]
                 [?if [= \$i 3] [then [break \$v]]
                   [else [?let [= \$w \$v] [= \$y [+ \$v 1]] [continue [+ \$i 1] [+ [* \$y \$y] \$w]]]]]]]
    (\$start, \$r, \$q, [- \$start 0])]]
[?def main (\$n) [\$grow \$n]]
[?for [in \$k (2, 2, 2, 25)] [yield [\$main \$k]]]
"

fn nown_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

// os.execute merges the run's stderr into its stdout: a collector trace
// line (VGC_GCTRACE, stderr, one write ending in a newline) can land in the
// middle of an answer line, e.g. at exit between the last answer and its
// newline (box-2 full suite, https://github.com/cx-home/cx-private/issues/2181).
// Cut every '[gc N] …' segment up to and including its newline first, then
// drop the cx- trace lines.
fn nown_body(out string) string {
	mut s := out
	for {
		i := s.index('[gc ') or { break }
		j := s.index_after('\n', i) or { -1 }
		s = if j < 0 { s[..i] } else { s[..i] + s[j + 1..] }
	}
	return s.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn test_a_collector_trace_inside_an_answer_line_is_not_the_answer() {
	gc := '[gc 9] marked=0MB goal=0MB headroom=256KB pause=682us arenas=1 spans=402 pool=1000KB trimmed=1496KB merged=0KB threads=2\n'
	walker := "'3'\n'31415'\n"
	assert nown_body("[gc 0] marked=0MB\n'3'\n'31415'" + gc) == nown_body(walker)
	assert nown_body("'3'\n'314" + gc + "15'\ncx-native: ran d7\n") == nown_body(walker)
}

fn test_a_bigint_name_is_owned_at_its_last_read_in_the_round() {
	dir := os.join_path(os.temp_dir(), 'cx_nown_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'own.cx')
	os.write_file(file, native_own_name_program) or { panic(err) }
	walker := nown_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('314159265358979323846264338327950288419716939937510582097494'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := nown_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 VGC_GCTRACE=1',
		file)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'main never answered natively: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: refused') || it.starts_with('cx-native: bail')
		|| it.starts_with('cx-native: fell back'))
	assert left.len == 0, 'the run left native code: ${left}'
	assert nown_body(native.output) == nown_body(walker.output), 'native ${native.output} vs walker ${walker.output}'
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut marks := 0
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			src := os.read_file(os.join_path(cdir, f)) or { '' }
			marks += src.count('/* cxn own name */')
		}
	}
	// the names owned at their last read: $acc in [+ $acc [* 2 $num]],
	// $den in [* $den $odd], $num in [* $num $k] (loop names), and the
	// round's $acc in [- $acc [* $den $d]], $num in [* $num 10] (let names)
	assert marks >= 5, 'a bigint name was never handed to its last operation (${marks} owned names): ${native.output}'
	cycles := lines.filter(it.starts_with('[gc ') && it.contains('] marked=')).len
	// 90 collections on core 041c0d29 (box-2, 1,500 digits: every term left
	// three limb arrays behind); owned names leave about none
	assert cycles <= 30, 'the spigot still feeds the collector: ${cycles} collections'
}

fn test_a_shared_or_twice_read_bigint_name_is_never_written() {
	dir := os.join_path(os.temp_dir(), 'cx_nown_g_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'guard.cx')
	os.write_file(file, native_own_name_guard_program) or { panic(err) }
	walker := nown_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('(6366805760909027000000000000000000, '), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := nown_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1', file)
	assert native.exit_code == 0, native.output
	assert nown_body(native.output) == nown_body(walker.output), 'native ${native.output} vs walker ${walker.output}'
}
