module main

import os
import testenv
import time

// connector_adapter_table_bytes_test.v — the live bytes the kind table
// (`c--adapter-table`) keeps for each adapter row
// (https://github.com/cx-home/cx-platform-connector/issues/61, DESIGN-61 (6)
// slice S8: "each row kept once").
//
// The table kept every row twice: under "all" (the element c--adapters
// answered) and under "by-kind" (the index). While the table is built the two
// share one tree, but the module's kept form is written out and read back, and
// after that they are two trees.
//
// Read: two copies of the module, the one under test and the same text with
// the table's [?const] bound to an empty map. A program binds the module (the
// module's consts are loaded with it), runs two full collections and prints
// the collector's live heap ($prof-mem-snapshot heap-bytes). The table's bytes
// are the difference; each arm runs four times and the first run (it writes
// the module's cache) is not read. Bar: at most ctb_row_bar bytes a row
// (connector main 6f0e272 reads 24,918 B a row on kit 44ace6369; the rows kept
// once read 13,251 B).
//
// The module read is CX_CONNECTOR_LIB when set, else this repository's
// stdlib/connector.cx; the cx is CONNECTOR_CX when set.

const ctb_row_bar = 14 * 1024

const ctb_const = '[?const c--adapter-table [\$c--adapter-table-build]]'

fn ctb_cx() string {
	p := os.getenv('CONNECTOR_CX')
	if p != '' {
		return p
	}
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

fn ctb_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const ctb_prog = '[?lib \'@LIB@\' as=connector]
[?lib \'cx-stdlib/env\' as=env]
[?let [= \$_a [\$prof-gc-trigger]] [= \$_b [\$prof-gc-trigger]]
  [\$env:write-line [?str \'LIVE {[\$attr [\$prof-mem-snapshot] "heap-bytes"]}\']]]
'

// ctb_live — the live heap after binding `lib`, the lowest of the 2nd to 4th runs (a run after the cache is written can still read the cold load).
fn ctb_live(dir string, lib string, arm string) i64 {
	prog := os.join_path(dir, 'prog-${arm}.cx')
	os.write_file(prog, ctb_prog.replace('@LIB@', lib)) or { panic(err) }
	mut reads := []i64{}
	for _ in 0 .. 4 {
		r :=
			os.execute('CX_NATIVE=0 ${ctb_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
		assert r.output.contains('LIVE '), 'adapter-table-bytes: the ${arm} program prints its live heap: ${r.output}'
		reads << r.output.all_after('LIVE ').all_before('\n').trim_space().i64()
	}
	println('adapter-table-bytes: ${arm} live ${reads}')
	mut low := reads[1]
	for x in reads[2..] {
		if x < low {
			low = x
		}
	}
	return low
}

fn test_61_s8_the_kind_table_keeps_each_row_once() {
	src := os.read_file(ctb_src()) or { panic(err) }
	assert src.contains(ctb_const), 'adapter-table-bytes: the module binds ${ctb_const}'
	rows := src.count('[adapter kind=')
	assert rows > 0, 'adapter-table-bytes: the module declares adapter rows'
	dir := os.join_path(os.temp_dir(), 'cx-ctb61-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	with := os.join_path(dir, 'with.cx')
	without := os.join_path(dir, 'without.cx')
	os.write_file(with, src) or { panic(err) }
	os.write_file(without, src.replace(ctb_const, '[?const c--adapter-table {}]')) or { panic(err) }
	table := ctb_live(dir, with, 'with') - ctb_live(dir, without, 'without')
	a_row := table / i64(rows)
	println('adapter-table-bytes: the table keeps ${table} B live, ${a_row} B a row (${rows} rows; bar ${ctb_row_bar})')
	assert a_row <= ctb_row_bar, 'connector-61-s8: the kind table keeps ${a_row} B a row live, over ${ctb_row_bar} (a row kept twice?)'
}

// The rows are the by-kind index's values (S8), and c--adapter-index keeps the
// FIRST row of a kind: the old "all" list and the index's values are the same
// rows only while every kind is declared once. Read on the built table: a copy
// of the module with one public def appended answers the count of rows
// c--adapters-build declares and the count of the index's keys; they are
// equal, and equal to the module text's row count.
const ctb_kinds_def = '
[?def ctb-kinds scope=public pure [returns string] ()
  [?str \'{[\$count [?to-sequence [\$c--adapters-build]/adapter]]} {[\$map-size [\$map-get \$c--adapter-table "by-kind"]]}\']]
'

const ctb_kinds_prog = '[?lib \'@LIB@\' as=connector]
[?lib \'cx-stdlib/env\' as=env]
[\$env:write-line [?str \'KINDS {[\$connector:ctb-kinds]}\']]
'

fn test_61_s8_every_kind_is_declared_once() {
	src := os.read_file(ctb_src()) or { panic(err) }
	rows := src.count('[adapter kind=')
	dir := os.join_path(os.temp_dir(), 'cx-ctk61-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'kinds.cx')
	os.write_file(lib, src + ctb_kinds_def) or { panic(err) }
	prog := os.join_path(dir, 'prog-kinds.cx')
	os.write_file(prog, ctb_kinds_prog.replace('@LIB@', lib)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${ctb_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	assert r.output.contains('KINDS '), 'adapter-table-kinds: the program prints the counts: ${r.output}'
	got := r.output.all_after('KINDS ').all_before('\n').trim_space().split(' ')
	println('adapter-table-kinds: ${got[0]} rows declared, ${got[1]} kinds in the index (${rows} rows in the text)')
	assert got.len == 2 && got[0] == got[1], 'connector-61-s8: c--adapters-build declares ${got[0]} rows but the by-kind index keeps ${got[1]} kinds (a kind declared twice?)'
	assert got[0].int() == rows, 'connector-61-s8: the built table holds ${got[0]} rows, the module text declares ${rows}'
}
