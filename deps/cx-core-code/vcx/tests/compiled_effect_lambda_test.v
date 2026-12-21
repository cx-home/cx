module main

import os
import testenv

// compiled_effect_lambda_test.v — an impure [?fn] body compiles (cx-examples#301,
// cx-platform-db#8: the [?reduce] step that makes one SQL round trip). The run
// makes each call of an impure native itself and logs it; a bail after one
// re-runs the call on the walker, which answers the logged calls from the log
// instead of acting again (compiled_effects.v). So the readings are the
// walker's and every statement runs exactly once: walker == compiled == native,
// the table's rows the same on all three. The re-run's pure calls before a
// logged one ([\$string 'q'] in `late`) answer as always. sqlite :memory: (the shipped cx
// carries the engine, db_access.md §2).

const prog = "[?def key-of (\$i) [\$string [+ 1 [% \$i 7]]]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT)']]
      [= \$ok [?reduce [\$range 1 40] [using [?fn (\$acc \$i) [?let [= \$w [\$sql-exec \$db 'INSERT INTO t VALUES (?)' [\$key-of \$i]]] [+ \$acc [cast [\$first [\$sql-query \$db 'SELECT count(*) AS n FROM t']/row/n] :int]]]]] [init 0]]]
      [= \$late [?reduce [\$range 1 5] [using [?fn (\$acc \$i) [?let [= \$w [\$sql-exec \$db 'INSERT INTO t VALUES (?)' [\$string 'q']]] [+ \$acc [cast [?if [= \$i 3] [then 'x'] [else '1']] :int]]]]] [init 0]]]
      [= \$bad [?reduce [\$range 1 2] [using [?fn (\$acc \$i) [+ \$acc [\$count [\$sql-exec \$db 'INSERT INTO nosuch VALUES (1)']]]]] [init 0]]]
      [= \$rows [\$first [\$sql-query \$db 'SELECT count(*) AS n FROM t']/row/n]]
      [= \$keys [\$first [\$sql-query \$db 'SELECT group_concat(k, \\'\\') AS s FROM t']/row/s]]
  (\$ok, \$late, \$bad, \$rows, \$keys)]"

fn run_arm(cx string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(prog)}')
	return r.output.trim_space()
}

fn test_an_impure_lambda_compiles_and_each_statement_runs_once() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	// ok: the running count 1..40 summed; late: three INSERTs, the third
	// step's cast refuses after its statement; bad: the engine's refusal;
	// 43 rows, the forty keys then three q's
	// the two errs as the walker words them, their positions included
	assert walker.starts_with('(820, [err code=cx-err:CXER0290 ') && walker.contains("at='5:") && walker.contains('[err code=cx-err:CXER1120 ')
		&& walker.contains("at='6:") && walker.contains("'43', '2345671234567123456712345671234567123456qqq')"), 'walker: ${walker}'
	compiled := run_arm(cx, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_efflam_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := run_arm(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native == walker, 'native ${native} vs walker ${walker}'
}
