module main

import os
import testenv

// native_forward_io_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta writes its 25,000,000-letter
// output a line at a time: 4.17 million [$io:write-string] calls). The io module's handle verbs that only forward
// their parameters to their native (forward_io_verbs: `[?def write-string … [$io-write-string $handle $s]]`) are
// answered by the native in the walker (forward_io_verbs_test.v); in a `cx build --native` executable, which links
// the link kit, forward_io_call answered none, so every call built the def's frame, bound its parameters and walked
// its body to the native: box-2 sample of fasta 25M native, 1,198 of ~3,000 samples under the write's host call,
// 190 of them in the native. Now the kit answers through the program's io slot — the native the def body's call
// reaches there (stdlib_builtin_chain_kit's io arm).
//
// The bar: a call of [$io:write-string] in an OUT costs at most 1.5x the processor instructions of the same OUT's
// call of the native [$io-write-string] directly (each the difference of the fewest instructions of three runs at
// 400,000 and at 1,000 lines, so the start-up is no part of it); both outputs equal the walker's. The bar read wall
// time (1.5x plus 20 ms) until https://github.com/cx-home/cx-private/issues/2188: in the whole-suite read of landed
// head 7f57c4c3c it went red under load only (900 ms against 514; 50 against 90 ms on a quiet box-2), the pattern of
// https://github.com/cx-home/cx-core-code/issues/458. Counted on box-2 (arm64): ~3.4 K instructions a verb call, ~5.1 K
// a direct one, the same to 1 % at any load. macOS gives the count (/usr/bin/time -l); elsewhere the row prints
// SKIP for the bar.

const fwd_verb_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io:write-string \$out "ACGTACGTAC\\n"]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$write "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

const fwd_prim_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io-write-string \$out "ACGTACGTAC\\n"]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$write "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

const fwd_small = 1000
const fwd_large = 400000

fn fwd_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make build-vcx-kit)')
		return false
	}
	return true
}

fn fwd_build(dir string, name string, prog string) string {
	cx := testenv.cx_bin()
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	out := os.join_path(dir, name)
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- ${fwd_small} > /dev/null')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// fwd_run: OUT's output for N, and the fewest processor instructions of three runs (-1 where the system gives no
// count: /usr/bin/time -l is macOS's)
fn fwd_run(dir string, out string, n int) (string, i64) {
	so := os.join_path(dir, 'out-${os.base(out)}-${n}.txt')
	tl := os.join_path(dir, 'time-${os.base(out)}-${n}.txt')
	timer := if os.user_os() == 'macos' { '/usr/bin/time -l -o ${os.quoted_path(tl)} ' } else { '' }
	mut best := i64(-1)
	for _ in 0 .. 3 {
		r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top ${timer}${os.quoted_path(out)} ${n} > ${os.quoted_path(so)}')
		assert r.exit_code == 0, '${out} ${n}: exits ${r.exit_code}: ${r.output}'
		assert !r.output.contains('cx-native: fell back'), '${out} ${n}: ${r.output}'
		for l in (os.read_file(tl) or { '' }).split_into_lines() {
			if l.contains('instructions retired') {
				c := l.trim_space().all_before(' ').i64()
				if c > 0 && (best < 0 || c < best) {
					best = c
				}
			}
		}
	}
	return os.read_file(so) or { '' }, best
}

fn test_a_native_io_verb_costs_its_native() {
	if !fwd_cc() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-fwd-io-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	verb := fwd_build(dir, 'verb', fwd_verb_program)
	prim := fwd_build(dir, 'prim', fwd_prim_program)
	cx := testenv.cx_bin()
	w := os.execute('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'verb.cx'))} ${fwd_small}')
	assert w.exit_code == 0, 'walker: ${w.output}'
	vs, vs0 := fwd_run(dir, verb, fwd_small)
	assert vs == w.output, 'verb ${fwd_small}: the native output differs from the walker\'s'
	_, ps0 := fwd_run(dir, prim, fwd_small)
	vl, vl0 := fwd_run(dir, verb, fwd_large)
	pl, pl0 := fwd_run(dir, prim, fwd_large)
	assert vl.len == 11 * fwd_large && vl == pl, 'verb ${fwd_large}: ${vl.len} bytes, the native ${pl.len}'
	if vs0 < 0 || ps0 < 0 || vl0 < 0 || pl0 < 0 {
		println('SKIP native_forward_io: this system gives no instruction count, so no bar')
		return
	}
	calls := f64(fwd_large - fwd_small)
	tv := f64(vl0 - vs0) / calls
	tp := f64(pl0 - ps0) / calls
	println('native_forward_io: a [\$io:write-string] call ${tv:.0f} instructions, the native called directly ${tp:.0f} (${tv / tp:.2f}x, bar 1.5x)')
	assert tv <= tp * 1.5, 'a [\$io:write-string] call costs ${tv:.0f} instructions, the native called directly ${tp:.0f}'
}
