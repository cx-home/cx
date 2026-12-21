module main

import os
import testenv

// for_effect_yield_list_test.v — https://github.com/cx-home/cx-core-code/issues/412 P1: a
// walker-iterated [?for] over a LIST whose yield calls an impure native (the connector's
// INSERT row, `[?for [in $r $recs] [yield [$sql-exec $db '…' [$map-get $r "id"] …]]]`) shares
// what one item's compiled yield run found unshadowed with the next item of the same walk
// (YieldLoopCache), as the bounded range walk does (compiled_effect_yield_walk_test). Each
// item re-checked every call site against the frames: six map-get, a string and the sql-exec.
// Neither changes a reading: an err at record k (the walk goes on, the err is the item), the
// statements' order, a walk nested in another walk's item, a parameter named map-get and a
// program def named map-get each read as the walker reads them, walker == compiled == native.

const prog = "[?def ins impure (\$db \$recs) [?do [?for [in \$r \$recs] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$map-get \$r \"k\"] [\$string [\$map-get \$r \"v\"]]]]] [\$sql-exec \$db 'SELECT 1']]]
[?def bad impure (\$db \$recs) [?to-array [?for [in \$r \$recs] [yield [\$sql-exec \$db [?if [= [\$map-get \$r \"k\"] \"c\"] [then 'INSERT INTO nosuch VALUES (?, ?)'] [else 'INSERT INTO t VALUES (?, ?)']] [\$map-get \$r \"k\"] \"e\"]]]]]
[?def shade impure (\$db \$recs \$map-get) [?do [?for [in \$r \$recs] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$map-get \$r \"k\"] \"s\"]]] null]]
[?def nest impure (\$db \$recs) [?do [?for [in \$r \$recs] [in \$q \$recs] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$map-get \$r \"k\"] [\$map-get \$q \"k\"]]]] null]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT, v TEXT)']]
      [= \$recs ({k: \"a\", v: 1.5}, {k: \"b\", v: -2.25}, {k: \"c\", v: 100}, {k: \"d\", v: 0.1}, {k: \"e\", v: 7})]
      [= \$a [\$ins \$db \$recs]]
      [= \$b [\$bad \$db \$recs]]
      [= \$c [\$shade \$db \$recs [?fn (\$m \$x) [?str \"z{[\$map-get \$m \$x]}\"]]]]
      [= \$d [\$nest \$db ({k: \"x\"}, {k: \"y\"})]]
      [= \$e [\$ins \$db \$recs]]
  ([\$count \$b], [\$nth \$b 3], [\$first [\$sql-query \$db 'SELECT group_concat(k || v, \\',\\') AS s FROM t']/row/s])]"

// a program def named map-get is what every item's [$map-get …] calls
const def_prog = "[?def map-get (\$m \$k) [?str \"D{\$k}\"]]
[?def ins impure (\$db \$recs) [?do [?for [in \$r \$recs] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?)' [\$map-get \$r \"k\"] \"v\"]]] null]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT, v TEXT)']]
      [= \$a [\$ins \$db ({k: \"a\"}, {k: \"b\"}, {k: \"c\"})]]
  [\$first [\$sql-query \$db 'SELECT group_concat(k || v, \\',\\') AS s FROM t']/row/s]]"

// the connector row's shape over five records: one walk, one compiled yield run per item
const row_prog = "[?def ins impure (\$db \$recs) [?do [?for [in \$r \$recs] [yield [\$sql-exec \$db 'INSERT INTO t VALUES (?, ?, ?)' [\$map-get \$r \"k\"] [\$map-get \$r \"n\"] [\$string [\$map-get \$r \"v\"]]]]] null]]
[?let [= \$db [\$sql-open 'sqlite::memory:']]
      [= \$t [\$sql-exec \$db 'CREATE TABLE t (k TEXT, n TEXT, v TEXT)']]
      [= \$a [\$ins \$db ({k: \"a\", n: \"p\", v: 1.5}, {k: \"b\", n: \"q\", v: 2.5}, {k: \"c\", n: \"r\", v: 3.5}, {k: \"d\", n: \"s\", v: 4.5}, {k: \"e\", n: \"t\", v: 5.5})]]
  [\$first [\$sql-query \$db 'SELECT group_concat(k || n || v, \\',\\') AS s FROM t']/row/s]]"

fn run_arm(cx string, p string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(p)}')
	return r.output.trim_space()
}

fn native_arm(cx string, p string, tag string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none
	}
	dir := os.join_path(os.temp_dir(), 'cx_efflist_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	return run_arm(cx, p, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
}

fn test_a_list_walks_effectful_yield_reads_as_the_walker() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, prog, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	// bad: the third record's statement refuses (an err item, the walk goes on: d and e
	// are written); shade: the parameter named map-get; nest: four statements in order
	assert walker.starts_with('(5, [err code=cx-err:CXER1120 ')
		&& walker.contains("'a1.5,b-2.25,c100,d0.1,e7,ae,be,de,ee,zas,zbs,zcs,zds,zes,xx,xy,yx,yy,a1.5,b-2.25,c100,d0.1,e7')"), 'walker: ${walker}'
	compiled := run_arm(cx, prog, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if native := native_arm(cx, prog, 'p') {
		assert native == walker, 'native ${native} vs walker ${walker}'
	}
}

fn test_a_program_def_named_map_get_still_shadows_the_builtin_in_a_list_walk() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, def_prog, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker == "'Dkv,Dkv,Dkv'", 'walker: ${walker}'
	compiled := run_arm(cx, def_prog, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if native := native_arm(cx, def_prog, 'd') {
		assert native == walker, 'native ${native} vs walker ${walker}'
	}
}

// the number: five items, one walk — items 2..5 start from item 1's checks (yc_loads=4;
// 0 before #412, when only a bounded range walk shared them)
fn test_a_list_walks_items_share_their_yields_checks() {
	cx := testenv.cx_bin()
	r := os.execute('CX_NATIVE=0 CX_EFF_STATS=1 ${os.quoted_path(cx)} --allow-write -e ${os.quoted_path(row_prog)}')
	out := r.output.trim_space()
	assert out.contains("'ap1.5,bq2.5,cr3.5,ds4.5,et5.5'"), 'out: ${out}'
	mut loads := -1
	for f in out.split(' ') {
		if f.starts_with('yc_loads=') {
			loads = f.all_after('yc_loads=').int()
		}
	}
	assert loads == 4, 'yc_loads=${loads} (want 4: items 2..5 of one walk): ${out}'
}
