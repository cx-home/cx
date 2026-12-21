module code

import cx
import os

// call_args_frame_alloc_test.v — cx-home/cx-platform-reference#15 (the CSV ->
// sqlite3 load, RULING BAR-15-TARGET (b)): the loader's per-row statement is
//
//   [$sql-exec $db sql-one $m.id $m.customer $m.total $m.status $m.updated_at]
//
// a seven-argument call. eval_call held up to four arguments in its own frame
// (cx-private#1836, stack_args) and gave a call of more a heap array of its
// own: 7 x 24 B a row, about a quarter of the bytes the 1M-row load allocates
// a row and so of its collections. A `sql-` verb reads its arguments and keeps
// none, so the frame holds them whatever their number up to eight: per 1,000
// rows the seven-argument call allocates what the three-argument call does.

fn cafa_sql_exec(name string, args []cx.Node) ?cx.Node {
	if name == 'sql-exec' {
		// the db pack's answer shape: [result changes=… last-rowid=…]
		return cx.mk_element(cx.Element{
			name:  'result'
			attrs: [cx.Attribute{
				name:  'changes'
				value: cx.sv_of(i64(args.len))
			}]
		})
	}
	return none
}

// cafa_prog is load.cx's sqlite arm (cx-platform-reference bulk-load/load.cx
// sql-rows) over ROWS records of its five fields: the statement a [?const],
// the per-row closure in an impure def, the changes read off the answer.
// FIELDS is the parameters the INSERT binds.
fn cafa_prog(rows int, fields string) string {
	return "[?const sql-one 'INSERT INTO orders VALUES (?)']\n" +
		'[?def sql-rows impure (\$db \$rs) [?reduce \$rs [using [?fn (\$k \$m) [+ \$k [\$sql-exec \$db sql-one ${fields}]@changes]]] [init 0]]]\n' +
		"[\$sql-rows 7 [?to-array [?for [in \$i [\$range 1 ${rows}]] [yield {id: 'a', customer: 'b', total: 'c', status: 'd', updated_at: 'e'}]]]]"
}

// cafa_per_1000 is the bytes 1,000 more rows of the program allocate (a run of
// 2,000 rows less a run of 1,000), and the answer of the 2,000-row run.
fn cafa_per_1000(fields string) (i64, string) {
	eval_code('', cafa_prog(1000, fields), 'cx') or { panic(err.msg()) } // warm
	a0 := gc_total_allocated()
	eval_code('', cafa_prog(1000, fields), 'cx') or { panic(err.msg()) }
	a1 := gc_total_allocated()
	out := eval_code('', cafa_prog(2000, fields), 'cx') or { panic(err.msg()) }
	a2 := gc_total_allocated()
	return i64(a2 - a1) - i64(a1 - a0), out.trim_space()
}

fn test_a_sql_verb_of_seven_arguments_allocates_no_argument_array_a_row() {
	if compiled_off_skip(@FN) {
		return
	}
	os.setenv('CX_NATIVE', '0', true)
	caps_set_all()
	effects_trace_disable()
	ring2_builtin_register(cafa_sql_exec, 'sql')
	ring2_impure_register(['sql-exec'])
	ring2_registry_seal()
	three, o3 := cafa_per_1000('\$m.id')
	seven, o7 := cafa_per_1000('\$m.id \$m.customer \$m.total \$m.status \$m.updated_at')
	// the fake answers its argument count as the changes: each call reached it
	// with all of them
	assert o3 == '${2000 * 3}', o3
	assert o7 == '${2000 * 7}', o7
	println('per 1,000 rows: three arguments ${three} B, seven arguments ${seven} B')
	// RED before: seven - three ~ 1,000 x (7 x 24 B, rounded) = 176,000 B
	assert seven - three < 16 * 1000, 'seven arguments: ${seven} B per 1,000 rows against ${three} B for three'
}
