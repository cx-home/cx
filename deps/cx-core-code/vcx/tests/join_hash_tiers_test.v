module main

import os
import testenv

// join_hash_tiers_test.v — https://github.com/cx-home/cx-core-code/issues/326: a [join] re-run at
// each row of an outer [join] over one source value, its build side reading the outer row's name
// ([= [+ $j.k $q.off] $o.a]) — and the same [join] re-run at each row of an outer [?for], and
// inside a def called once per offset — answers each row its own matches, in every tier: walker
// (no compiled defs), compiled, native. a release cx of 12-01: [[3], [], []] for
// [[3], [2], [1]] on the walker and compiled arms.

const jt_program = '[?def near (\$c \$os \$off) [?to-array [?for [in \$o \$os] [join \$c on [= [+ \$j.k \$off] \$o.a] as=j] [yield \$j.n]]]]
[?let [= \$c [?for [in \$i [\$range 1 3]] [yield {k: \$i, n: \$i}]]]
      [= \$os [?for [in \$i [\$range 3 3]] [yield {a: \$i}]]]
      [= \$offs [?for [in \$i [\$range 0 2]] [yield {id: \$i, off: \$i}]]]
  ([?to-array [?for [in \$r \$offs] [join \$offs on [= \$q.id \$r.id] as=q]
     [yield [?to-array [?for [in \$o \$os] [join \$c on [= [+ \$j.k \$q.off] \$o.a] as=j] [yield \$j.n]]]]]],
   [?to-array [?for [in \$off [\$range 0 2]] [yield [?to-array [?for [in \$o \$os] [join \$c on [= [+ \$j.k \$off] \$o.a] as=j] [yield \$j.n]]]]]],
   [?to-array [?for [in \$r \$offs] [yield [\$near \$c \$os \$r.off]]]])]'

fn test_a_join_build_side_reading_the_outer_row_answers_alike_in_every_tier() {
	dir := os.join_path(os.temp_dir(), 'cx_jh326_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'jt.cx')
	os.write_file(prog, jt_program) or { panic(err) }
	cx := testenv.cx_bin()
	want := '([[3], [2], [1]], [[3], [2], [1]], [[3], [2], [1]])'
	for env in ['CX_COMPILED_DEFS=0 CX_NATIVE=0', 'CX_NATIVE=0',
		'HOME=${os.quoted_path(dir)} CX_NATIVE=sync'] {
		r := os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, '${env}: ${r.output}'
		assert r.output.trim_space() == want, '${env}: ${r.output}'
	}
}
