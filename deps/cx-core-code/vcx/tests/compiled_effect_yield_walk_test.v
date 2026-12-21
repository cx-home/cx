module main

import os
import testenv

// compiled_effect_yield_walk_test.v — an effectful yield's compiled run per
// item (cx-examples#302) carries what one item of a bounded range walk found
// unshadowed to the next item of the same walk (YieldLoopCache), and takes a
// statement's arguments from the run's own slots. Neither changes a reading:
// a walk nested in another walk's item starts its own checks; a def whose
// parameter shadows a top-level def's name calls the parameter; the same def
// called again reads the same; every statement runs once. walker == compiled
// == native, the table's rows the same on all three.

const prog = "[?def key-of (\$i) [\$string [+ 1 [% \$i 7]]]]
[?def nest impure (\$db) [?do [?for [in \$j [\$range 1 2]] [in \$i [\$range 1 3]] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$key-of \$i] [\$string \$j]]]] [\$sql-exec \$db 'SELECT 1']]]
[?def shade impure (\$db \$key-of) [?do [?for [in \$i [\$range 1 3]] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$key-of \$i] 'p']]] [\$sql-exec \$db 'SELECT 1']]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT, v TEXT)']]
      [= \$a [\$nest \$db]]
      [= \$b [\$shade \$db [?fn (\$x) [\$string [* \$x 100]]]]]
      [= \$c [\$nest \$db]]
  [\$first [\$sql-query \$db 'SELECT group_concat(k || v, \\',\\') AS s FROM t']/row/s]]"

fn run_arm(cx string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(prog)}')
	return r.output.trim_space()
}

fn test_a_walks_items_share_their_yields_checks_and_the_readings_are_the_walkers() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker == "'21,31,41,22,32,42,100p,200p,300p,21,31,41,22,32,42'", 'walker: ${walker}'
	compiled := run_arm(cx, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_effwalk_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := run_arm(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native == walker, 'native ${native} vs walker ${walker}'
}

// a [?reduce] over a range keeps its step's checks across the fold's calls
// (env.lcache): a step reading a statement per item, through the def it
// captured or through a parameter of the same name, folds as the walker does
const fold_prog = "[?def key-of (\$i) [\$string [+ 1 [% \$i 7]]]]
[?def sum impure (\$db \$n) [?reduce [\$range 1 \$n] [using [?fn (\$a \$i) [+ \$a [cast [\$first [\$sql-query \$db 'SELECT ? + 0 AS v' [\$key-of \$i]]/row/v] :int]]]] [init 0]]]
[?def via impure (\$db \$key-of) [?reduce [\$range 1 3] [using [?fn (\$a \$i) [+ \$a [cast [\$first [\$sql-query \$db 'SELECT ? + 0 AS v' [\$key-of \$i]]/row/v] :int]]]] [init 0]]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
  ([\$sum \$db 20], [\$via \$db [?fn (\$x) [\$string [* \$x 100]]]], [\$via \$db \$key-of], [\$sum \$db 20])]"

fn run_fold(cx string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(fold_prog)}')
	return r.output.trim_space()
}

fn test_a_folds_step_calls_share_their_checks_and_the_readings_are_the_walkers() {
	cx := testenv.cx_bin()
	walker := run_fold(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	// key-of 1..20 sums to 83; the parameter's 100, 200, 300 to 600; key-of 1..3 to 9
	assert walker == '(83, 600, 9, 83)', 'walker: ${walker}'
	compiled := run_fold(cx, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_efffold_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := run_fold(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native == walker, 'native ${native} vs walker ${walker}'
}
