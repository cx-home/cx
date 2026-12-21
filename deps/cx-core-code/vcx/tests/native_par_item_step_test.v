module main

import os
import testenv

// native_par_item_step_test.v — https://github.com/cx-home/cx-private/issues/2119
// the 16,000 peak split (NOTE design-private2119h 20:59 ET 12-05): what a
// [par] worker's arena holds while it runs an item. Every worker of a call on
// the kept threads is live while the call's last items run, so what one item
// lets gather in its worker's arena is under the call's peak once a worker:
// a map of 2,000-byte packed rows held two 64 KB chunks a worker, 92-94 KB
// resident, 1.7 MB of an 18-worker call (box-p split-e1.rc). A row bumped
// about 65 KB of its arena: a list header for each byte's summed
// comprehension (16 B x 2,000, never used — the sum folds its yields), the
// row's word list grown by doubling from 8 (32.7 KB for a 16 KB list), and
// the rounds gave back only past a constant 32,768 B. The three cuts:
// - CX_NATIVE_SUM_NOLIST (=0: the arm before): a summed comprehension's own
//   array is the shared empty one;
// - CX_NATIVE_FOR_COUNTED (=0): a comprehension over [$range LO HI] makes its
//   array at the range's count once;
// - CX_NATIVE_PAR_ITEM_STEP (=0): a comprehension's rounds give back at their
//   arena's step, 2 KB in a [par] worker's arena;
// - CX_NATIVE_FOR_ROUND_TOP (=0): the round mark is taken at the top of the
//   first yielding round, not at its yield — a claim's first item stayed
//   under the mark beside the current one (34.8 KB a worker with the three
//   cuts above alone, box-p rs1.log: a third page).
// Read from executables built `cx build --native --native-only` of a program
// whose [par] map packs 2,000 bytes an item (each byte a sum of eight):
// - CX_NATIVE_TRACE names each worker's arena reach (the most bytes of its
//   chunks it bumped through): by default no worker passes 24,000 B (one
//   item's 16 KB list and the worker's own), and each arm before, built with
//   its switch at 0, reaches at least 4,096 B further;
// - the executables write the same bytes.

const nis_lib = '[?lib \'cx-stdlib/bytes\' as=bytes]
[?def line (\$size \$y)
  [?let [= \$packed [?for [in \$j [\$range 0 [- [\$idiv [+ \$size 7] 8] 1]]]
                     [yield [\$sum [?for [in \$k [\$range 0 7]]
                                    [yield [?let [= \$x [+ [+ [* 8 \$j] \$k] \$y]]
                                             [?if [< [- [* \$x \$x] [* [\$idiv [* \$x \$x] 7] 7]] 3]
                                               [then [\$pow 2 [- 7 \$k]]]
                                               [else 0]]]]]]]]]
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def lines scope=public (\$size \$from \$to)
  [\$bytes:concat ([?splice [?map [\$range \$from [- \$to 1]] [using [\$line \$size _]] [par]]])]]
[?def main scope=public (\$size \$rows)
  [\$lines \$size 0 \$rows]]
'

const nis_run = '[?lib \'./lines.cx\' as=s]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?do [\$io:write-file-bytes "/dev/stdout" [\$s:main [\$str:to-int [\$nth [\$env:argv] 2]] [\$str:to-int [\$nth [\$env:argv] 3]]]]
     [\$env:exit 0]]
'

// nis_run_out runs CMD with its stdout to a file of DIR and its stderr to
// another: (exit code, bytes, stderr)
fn nis_run_out(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// nis_reach reads the workers' arena reaches from a run's trace: (the
// largest, the workers that named one)
fn nis_reach(trace string) (i64, int) {
	mut hi := i64(-1)
	mut n := 0
	for l in trace.split_into_lines() {
		if !l.starts_with('cx-native: [par] worker arena reached ') {
			continue
		}
		r := l.all_after('arena reached ').all_before(' ').i64()
		n++
		if r > hi {
			hi = r
		}
	}
	return hi, n
}

// nis_build builds the program with ENV (a switch at 0, or nothing) into
// DIR/NAME and runs it once under the trace: (bytes, largest reach, workers)
fn nis_build(cx string, dir string, name string, env string) (string, i64, int) {
	hm := 'HOME=${os.quoted_path(dir)}'
	out := os.join_path(dir, name)
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' sh -c ${os.quoted_path('cd ${os.quoted_path(dir)} && env ${hm} ${env} ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o ${os.quoted_path(out)} -- 16000 64')}")
	assert b.exit_code == 0, '--native-only build (${name}): ${b.output}'
	rc, bytes, e := nis_run_out(dir, name,
		'env ${hm} ${env} CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 16000 720')
	assert rc == 0, 'run (${name}): ${e}'
	hi, n := nis_reach(e)
	assert n > 0, '${name}: no [par] worker named its arena reach: ${e.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	return bytes, hi, n
}

fn test_a_par_worker_item_leaves_nothing_in_its_arena() {
	$if !vgc ? {
		return
	}
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nis-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'lines.cx'), nis_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), nis_run) or { panic(err) }
	b1, r1, w := nis_build(cx, dir, 'on', 'CX_NIS_ARM=on')
	ba, ra, _ := nis_build(cx, dir, 'sum0', 'CX_NATIVE_SUM_NOLIST=0')
	bb, rb, _ := nis_build(cx, dir, 'cnt0', 'CX_NATIVE_FOR_COUNTED=0')
	bc, rc, _ := nis_build(cx, dir, 'step0', 'CX_NATIVE_PAR_ITEM_STEP=0')
	bd, rd, _ := nis_build(cx, dir, 'top0', 'CX_NATIVE_FOR_ROUND_TOP=0')
	b0, r0, _ := nis_build(cx, dir, 'all0',
		'CX_NATIVE_SUM_NOLIST=0 CX_NATIVE_FOR_COUNTED=0 CX_NATIVE_PAR_ITEM_STEP=0 CX_NATIVE_FOR_ROUND_TOP=0')
	println('native_par_item_step: 720 items of 2,000 packed bytes, ${w} workers: a worker\'s arena reached ${r1} B at most; ${ra} B with CX_NATIVE_SUM_NOLIST=0, ${rb} B with CX_NATIVE_FOR_COUNTED=0, ${rc} B with CX_NATIVE_PAR_ITEM_STEP=0, ${rd} B with CX_NATIVE_FOR_ROUND_TOP=0, ${r0} B with the four at 0')
	assert b1.len == 720 * 2000, 'bytes: ${b1.len}'
	assert ba == b1 && bb == b1 && bc == b1 && bd == b1 && b0 == b1, 'the arms write different bytes (${b1.len} / ${ba.len} / ${bb.len} / ${bc.len} / ${bd.len} / ${b0.len})'
	assert r1 <= 24000, 'a [par] worker\'s arena reached ${r1} B for items of a 2,000-word list (${r0} B with the four switches at 0)'
	assert ra >= r1 + 4096, 'CX_NATIVE_SUM_NOLIST=0 reaches ${ra} B vs ${r1} B: it is not the arm before'
	assert rb >= r1 + 4096, 'CX_NATIVE_FOR_COUNTED=0 reaches ${rb} B vs ${r1} B: it is not the arm before'
	assert rc >= r1 + 4096, 'CX_NATIVE_PAR_ITEM_STEP=0 reaches ${rc} B vs ${r1} B: it is not the arm before'
	assert rd >= r1 + 4096, 'CX_NATIVE_FOR_ROUND_TOP=0 reaches ${rd} B vs ${r1} B: it is not the arm before'
}
