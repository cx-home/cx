module main

import os
import testenv

// native_lean_count_test.v — https://github.com/cx-home/cx-core-code/issues/473
// slice S1: an array or sequence argument the def only counts or hands on is
// signed opaque. native_lean_sig (cx-core-code#371) signed only a MAP argument
// of more than native_lean_items values opaque; an array argument kept its full
// shape, so a ready call converted every item of it (NIn.give) to read its
// length. cx-platform-connector's sync s--page-fast — three [$count]s of the
// page's records and decoded objects and one of the path's segments — converted
// ~795 values at each of its 98 calls on connector#75's row at 12,000 records:
// 77,894 of the run's 137,623 given values and 4.55 ms of conversion
// (CX_NATIVE_CALL_PROF). An array or sequence argument of more than
// native_lean_items values now signs opaque when every read of its parameter in
// the def's body is the one argument of a [$count] / [$arr-size] or an argument
// of a def call; [$count] of the opaque argument reads the node's length.
//   a — a def shaped like s--page-fast, called 100 times with two 200-item
//       sequences of records, converts neither (before: 39,091 values over 97
//       calls on core 2633cf7a7, ~400 a call; after: 97, its one-item third
//       argument), and
//       answers as the walker
//   b — a def that iterates its 8,000-int argument (and counts it) keeps its
//       full signature (no opaque try), runs natively and answers as the walker
//   c — a def that hands its 8,000-int argument to a def that iterates it
//       keeps its full signature too (spectral-norm's ata over times: signed
//       opaque, its unit lost times' loop, 1.13x instructions — box-p 15:11 ET
//       12-17 on d5c7d147c)

const nlc_fast = '[?def page-fast (\$records \$items \$segs) [and [= [\$count \$segs] 1] [and [> [\$count \$items] 0] [= [\$count \$items] [\$count \$records]]]]]
[?let [= \$recs [?to-sequence [?for [in \$i [\$range 1 200]] [yield {id: \$i, n: [* \$i 2]}]]]]
      [= \$its [?to-sequence [?for [in \$i [\$range 1 200]] [yield {k: \$i}]]]]
      [= \$segs ("id")]
  [?to-sequence [?for [in \$k [\$range 1 100]] [yield [\$page-fast \$recs \$its \$segs]]]]]'

const nlc_iter = '[?def tally (\$xs) [+ [\$count \$xs] [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]]
[?let [= \$big [?to-sequence [\$range 1 8000]]] ([\$tally \$big], [\$tally \$big], [\$tally \$big], [\$tally \$big])]'

const nlc_pass = '[?def tally (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]
[?def fwd (\$xs) [+ [\$tally \$xs] 1]]
[?let [= \$big [?to-sequence [\$range 1 8000]]] ([\$fwd \$big], [\$fwd \$big], [\$fwd \$big], [\$fwd \$big])]'

fn nlc_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	path := os.join_path(os.temp_dir(), 'cx_nlc_${os.getpid()}_${program.len}.cx')
	os.write_file(path, program) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	return os.execute('${env} ${os.quoted_path(cx)} ${os.quoted_path(path)}')
}

// nlc_prof — the calls and the values given, summed over the run's
// [ncall-prof …] lines (CX_NATIVE_CALL_PROF=1), and the output without them
// or the trace's cx- lines
fn nlc_prof(out string) (u64, u64, string) {
	mut calls := u64(0)
	mut gives := u64(0)
	mut rest := out
	for {
		i := rest.index('[ncall-prof ') or { break }
		j := rest.index_after(']', i) or { break }
		line := rest[i..j + 1]
		for f in line.trim('[]').split(' ') {
			if f.starts_with('calls=') {
				calls += f.all_after('=').u64()
			} else if f.starts_with('gives=') {
				gives += f.all_after('=').u64()
			}
		}
		rest = rest[..i] + rest[j + 1..]
	}
	return calls, gives, rest.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn nlc_native_env(tag string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nlc_home_${os.getpid()}_${tag}')
	os.mkdir_all(dir) or { panic(err) }
	return 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} CX_NATIVE=sync CX_NATIVE_CALL_PROF=1 CX_NATIVE_TRACE=1'
}

fn test_a_counted_sequences_are_not_converted_at_each_call() {
	walker := nlc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nlc_fast)
	assert walker.exit_code == 0, walker.output
	env := nlc_native_env('a') or { return }
	nat := nlc_run(env, nlc_fast)
	assert nat.exit_code == 0, nat.output
	calls, gives, out := nlc_prof(nat.output)
	println('nlc a: ${calls} native calls gave ${gives} values')
	assert calls >= 50, 'a: page-fast did not run natively (${calls} calls): ${nat.output}'
	// one value a call at most: the one-item \$segs sequence keeps its full
	// shape (under native_lean_items) and gives itself
	assert gives <= calls, 'a: ${calls} native calls converted ${gives} values (${gives / calls} a call): the counted sequences were converted at every call'
	assert nat.output.contains('/3 signs its big collection arguments opaque'), 'a: no opaque signature: ${nat.output}'
	assert out == walker.output.trim_space(), 'a: native ${out} vs walker ${walker.output}'
}

fn test_b_a_def_that_iterates_its_big_argument_keeps_its_full_signature() {
	walker := nlc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nlc_iter)
	assert walker.exit_code == 0, walker.output
	env := nlc_native_env('b') or { return }
	nat := nlc_run(env, nlc_iter)
	assert nat.exit_code == 0, nat.output
	calls, _, out := nlc_prof(nat.output)
	assert calls >= 1, 'b: the iterating def ran no native call: ${nat.output}'
	assert !nat.output.contains('/1 signs its big collection arguments opaque'), 'b: the iterating def was tried opaque: ${nat.output}'
	assert out == walker.output.trim_space(), 'b: native ${out} vs walker ${walker.output}'
}

fn test_c_a_def_that_hands_its_big_argument_to_a_def_keeps_its_full_signature() {
	walker := nlc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nlc_pass)
	assert walker.exit_code == 0, walker.output
	env := nlc_native_env('c') or { return }
	nat := nlc_run(env, nlc_pass)
	assert nat.exit_code == 0, nat.output
	_, _, out := nlc_prof(nat.output)
	assert !nat.output.contains('/1 signs its big collection arguments opaque'), 'c: a def that hands its argument on was tried opaque: ${nat.output}'
	assert out == walker.output.trim_space(), 'c: native ${out} vs walker ${walker.output}'
}
