module main

import os
import testenv

// compiled_effect_yield_test.v — the yield of a walker-iterated [?for] whose
// expression calls an impure native runs compiled per item (cx-examples#302:
// sql-roundtrips' INSERT loop, `[?for [in $i …] [yield [$sql-exec …]]]` in an
// impure def). Each item's run logs its calls; a bail after one re-runs that
// item's yield on the walker, which answers the logged calls from the log. So
// the readings are the walker's and every statement runs exactly once:
// walker == compiled == native, the table's rows the same on all three.

const prog = "[?def key-of (\$i) [\$string [+ 1 [% \$i 7]]]]
[?def ins impure (\$db \$n) [?do [\$sql-exec \$db 'BEGIN'] [?for [in \$i [\$range 1 \$n]] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$key-of \$i] [?str \"v {\$i}\"]]]] [\$sql-exec \$db 'COMMIT']]]
[?def late impure (\$db) [?to-array [?for [in \$i [\$range 1 5]] [yield [?let [= \$w [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' 'q' [\$string \$i]]] [cast [?if [= \$i 3] [then 'x'] [else '1']] :int]]]]]]
[?def bad impure (\$db) [?to-array [?for [in \$i [\$range 1 2]] [yield [\$sql-exec \$db 'INSERT INTO nosuch VALUES (1)']]]]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT, v TEXT)']]
      [= \$a [\$ins \$db 40]]
      [= \$b [\$late \$db]]
      [= \$c [\$bad \$db]]
      [= \$rows [\$first [\$sql-query \$db 'SELECT count(*) AS n FROM t']/row/n]]
      [= \$keys [\$first [\$sql-query \$db 'SELECT group_concat(k, \\'\\') AS s FROM t']/row/s]]
  (\$b, \$c, \$rows, \$keys)]"

fn run_arm(cx string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(prog)}')
	return r.output.trim_space()
}

fn test_an_impure_yield_runs_compiled_per_item_and_each_statement_runs_once() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	// late: five INSERTs, the third item's cast refuses after its statement
	// (an err item, the walk goes on); bad: the engine's refusal, twice;
	// 45 rows, the forty keys then five q's
	assert walker.contains('[err code=cx-err:CXER0290 ') && walker.contains('[err code=cx-err:CXER1120 ')
		&& walker.contains("'45', '2345671234567123456712345671234567123456qqqqq')"), 'walker: ${walker}'
	compiled := run_arm(cx, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_effyield_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := run_arm(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native == walker, 'native ${native} vs walker ${walker}'
}
