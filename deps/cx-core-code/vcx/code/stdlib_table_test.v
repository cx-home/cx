module code

import os
import cx

// stdlib_table_test.v: conformance/stdlib/table.cxd run through the evaluator, and the verbs of
// cx-stdlib/table answered over a list of maps and over the same rows as a shaped record list,
// byte for byte (table.md §1, §8; L86; cx-core-code#164–#168).

struct TableCase {
	id   string
	src  string
	out  string
	err  string
}

fn table_corpus() []TableCase {
	path := os.join_path(os.dir(os.dir(os.dir(@FILE))), 'conformance', 'stdlib', 'table.cxd')
	text := os.read_file(path) or { panic(err) }
	mut cases := []TableCase{}
	for part in text.split(' [case id=')[1..] {
		id := part.all_before(' ')
		src := part.all_after('[in-code [#\n').all_before('\n#]]')
		if part.contains('[out-err [# ') {
			cases << TableCase{
				id:   id
				src:  src
				err:  part.all_after('[out-err [# ').all_before(' #]]')
			}
		} else {
			cases << TableCase{
				id:   id
				src:  src
				out:  if part.contains('[out-text [#\n') {
					part.all_after('[out-text [#\n').all_before('\n#]]')
				} else {
					part.all_after('[out-text [# ').all_before(' #]]')
				}
			}
		}
	}
	return cases
}

fn table_eval(prog string) string {
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_table_corpus_answers_as_written() {
	caps_set_all()
	effects_trace_disable()
	cases := table_corpus()
	assert cases.len >= 60
	mut bad := []string{}
	for c in cases {
		got := table_eval(c.src).trim_space()
		if c.err != '' {
			if !got.contains(c.err) {
				bad << '${c.id}: expected ${c.err}, got ${got}'
			}
		} else if got != c.out {
			bad << '${c.id}:\n  expected ${c.out}\n  got      ${got}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// the shaped path: the same rows read from a CSV file through a comprehension (a shaped record
// list) and written as a literal list of maps answer every verb identically
const table_shaped_rows = 60
const table_g3 = ['a', 'b', 'c']

fn table_rows_csv() string {
	mut sb := []string{cap: table_shaped_rows + 1}
	sb << 'g,t,v'
	for i in 0 .. table_shaped_rows {
		sb << '${table_g3[i % 3]},${i / 3},${(i * 37) % 23}'
	}
	return sb.join('\n') + '\n'
}

fn table_rows_literal() string {
	mut items := []string{}
	for i in 0 .. table_shaped_rows {
		items << '{g: ${table_g3[i % 3]}, t: ${i / 3}, v: ${(i * 37) % 23}}'
	}
	return '(' + items.join(', ') + ')'
}

const table_shaped_verbs = {
	'pivot':     '[\$table:pivot \$d {index: "g", columns: "t", values: "v", agg: :sum}]'
	'unpivot':   '[\$table:unpivot \$d {index: "g"}]'
	'rolling':   '[\$table:rolling \$d "v" {size: 3, agg: :mean, as: "m", partition: "g"}]'
	'expanding': '[\$table:expanding \$d "v" {agg: :max, as: "m", partition: "g", order: "v"}]'
	'rank':      '[\$table:rank \$d {order: "v", method: :dense, as: "r", partition: "g"}]'
	'lag':       '[\$table:lag \$d "v" {n: 2, as: "p", partition: "g"}]'
	'drop':      '[\$table:drop-missing [\$table:lead \$d "v" {as: "n", partition: "g"}] {columns: ["n"], of: null}]'
	'fill':      '[\$table:fill [\$table:lead \$d "v" {as: "n", partition: "g"}] {columns: ["n"], with: :forward}]'
	'asof':      '[\$table:asof-join \$d \$d {on: "t", by: "g"}]'
	'join':      '[\$join \$d \$d {on: ["g", "t"], type: :outer, as: :records}]'
}

fn test_the_verbs_answer_the_same_over_a_shaped_list_and_a_list_of_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-shaped-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, table_rows_csv()) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	for name, q in table_shaped_verbs {
		shaped := table_eval(libs +
			"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {g: \$r.g, t: [cast \$r.t :int], v: [cast \$r.v :int]}]]]\n  ${q}]")
		maps := table_eval(libs + '[?let [= \$d ${table_rows_literal()}]\n  ${q}]')
		assert !maps.starts_with('ERR '), '${name}: ${maps}'
		assert shaped == maps, '${name}: the shaped list answers differently from the list of maps'
	}
}

// cx-core-code#168: drop-missing over a shaped record list reads the columns' presence and validity
// (columnar.md §6.6) and answers what it answers over the same records as a list of maps — a null
// cell (v) and an absent key (w) apart, under every of: and how:, with the columns named and not
fn test_drop_missing_over_columns_answers_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-drop-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut csv := ['g,t,v']
	mut lit := []string{}
	for i in 0 .. table_shaped_rows {
		v := if i % 4 == 1 { '' } else { '${(i * 37) % 23}' }
		csv << '${table_g3[i % 3]},${i},${v}'
		vv := if v == '' { 'null' } else { v }
		w := if i % 5 == 0 { '' } else { ', w: ${i % 7}' }
		lit << '{g: ${table_g3[i % 3]}, t: ${i}, v: ${vv}${w}}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$d [?for [in \$r \$x] [= \$t [cast \$r.t :int]] [yield [?if [= [% \$t 5] 0] [then {g: \$r.g, t: \$t, v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]]}] [else {g: \$r.g, t: \$t, v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [% \$t 7]}]]]]]"
	for q in ['{columns: ["v"]}', '{columns: ["w"]}', '{columns: ["v", "w"], how: :all}',
		'{columns: ["v", "w"], of: :absent}', '{columns: ["v", "w"], of: null}', '{}',
		'{of: null, how: :all}', '{columns: ["v", "nope"]}', '{columns: ["nope"], of: null}'] {
		before := g_table_column_runs
		shaped := table_eval(libs +
			"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:drop-missing \$d ${q}]]")
		ran := g_table_column_runs > before
		maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n  [\$table:drop-missing \$d ${q}]]')
		assert !maps.starts_with('ERR '), '${q}: ${maps}'
		assert shaped == maps, '${q}: the columns answer differently from the maps:\n${shaped}\n${maps}'
		assert ran, '${q}: the column kernel did not answer'
	}
}

// cx-core-code#168: fill with: forward / backward over a shaped record list gathers each filled
// column by a source row per row (columnar.md §6.6) and answers what fill answers over the same
// records as a list of maps — null cells (v), absent keys (w), leading and trailing gaps, every of:.
// Shape b puts the absent key before one the records have: fill adds a key after the record's own,
// which that shape cannot hold, so the records answer (the column kernel must not).
fn test_fill_forward_and_backward_over_columns_answer_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut csv := ['g,t,v']
	mut lit_a := []string{}
	mut lit_b := []string{}
	for i in 0 .. table_shaped_rows {
		v := if i % 4 == 1 || i == table_shaped_rows - 1 { '' } else { '${(i * 37) % 23}' }
		csv << '${table_g3[i % 3]},${i},${v}'
		vv := if v == '' { 'null' } else { v }
		w := if i % 5 == 0 { '' } else { 'w: ${i % 7}' }
		lit_a << '{g: ${table_g3[i % 3]}, t: ${i}, v: ${vv}${if w == '' { '' } else { ', ' + w }}}'
		lit_b << '{g: ${table_g3[i % 3]}, t: ${i}, ${if w == '' { '' } else { w + ', ' }}v: ${vv}}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	vcell := "[?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]]"
	load_a := "[= \$d [?for [in \$r \$x] [= \$t [cast \$r.t :int]] [yield [?if [= [% \$t 5] 0] [then {g: \$r.g, t: \$t, v: ${vcell}}] [else {g: \$r.g, t: \$t, v: ${vcell}, w: [% \$t 7]}]]]]]"
	load_b := "[= \$d [?for [in \$r \$x] [= \$t [cast \$r.t :int]] [yield [?if [= [% \$t 5] 0] [then {g: \$r.g, t: \$t, v: ${vcell}}] [else {g: \$r.g, t: \$t, w: [% \$t 7], v: ${vcell}}]]]]]"
	kernel := ['{columns: ["v"], with: :forward}', '{columns: ["v"], with: :backward}',
		'{columns: ["w"], with: :forward}', '{columns: ["w"], with: :backward}', '{with: :forward}',
		'{with: :backward, of: null}', '{columns: ["v", "w"], with: :forward, of: :absent}',
		'{columns: ["v", "nope"], with: :backward}', '{columns: ["nope"], with: :forward}']
	records := ['{columns: ["v"], with: :forward, partition: "g"}', '{columns: ["v"], with: :interpolate}',
		'{columns: ["v"], value: 0}']
	mut queries := kernel.clone()
	queries << records
	for shape in ['a', 'b'] {
		load := if shape == 'a' { load_a } else { load_b }
		lit := if shape == 'a' { lit_a.join(', ') } else { lit_b.join(', ') }
		for q in queries {
			before := g_table_column_runs
			shaped := table_eval(libs +
				"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:fill \$d ${q}]]")
			ran := g_table_column_runs > before
			maps := table_eval(libs + '[?let [= \$d (${lit})]\n  [\$table:fill \$d ${q}]]')
			assert !maps.starts_with('ERR '), '${shape} ${q}: ${maps}'
			assert shaped == maps, '${shape} ${q}: the columns answer differently from the maps:\n${shaped}\n${maps}'
			if shape == 'a' {
				assert ran == (q in kernel), '${shape} ${q}: the column kernel ran: ${ran}'
			}
		}
	}
	// shape b: the absent key w comes before v, which every record has
	before := g_table_column_runs
	_ := table_eval(libs + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load_b}\n  [\$table:fill \$d {columns: [\"w\"], with: :forward}]]")
	assert g_table_column_runs == before, 'shape b: the column kernel answered a fill it cannot hold'
}

// cx-core-code#168: a fill's source row may sit in an earlier (later) chunk, or several chunks away:
// a run of nulls across the boundary at chunk_rows_max, and a chunk of nulls only, filled from the
// other chunks on one core and on one core per chunk — the column kernel answers what the records
// answer (one partition by a constant column reads the records).
fn test_fill_over_columns_reaches_across_chunks() {
	dir := os.join_path(os.temp_dir(), 'cx-table-fill2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	// two chunks, a run across the boundary; three chunks, the middle one every row null, so the
	// first chunk's last value (the third's first, backward) fills the whole of it and past it.
	// Each chunk is filled on its own core, entered with the value the walk carries into it.
	m := cx.chunk_rows_max
	layouts := {
		'two':   70000
		'three': 2 * m + 1000
	}
	for lname, n in layouts {
		mut csv := ['k,t,v']
		for i in 0 .. n {
			gap := if lname == 'two' { i >= m - 3 && i < m + 3 } else { i >= m && i < 2 * m }
			v := if gap || i % 97 == 5 { '' } else { '${i % 101}' }
			csv << 'a,${i},${v}'
		}
		path := os.join_path(dir, '${lname}.csv')
		os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
		load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {k: \$r.k, t: [cast \$r.t :int], v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]]}]]]"
		for workers in [1, 3] {
			g_fused_workers = workers
			for with in ['forward', 'backward'] {
				before := g_table_column_runs
				cols := table_eval(libs + '[?let ${load}\n  [\$table:fill \$d {columns: ["v"], with: :${with}}]]')
				assert g_table_column_runs > before, '${lname} ${with}: the column kernel did not answer'
				recs := table_eval(libs + '[?let ${load}\n  [\$table:fill \$d {columns: ["v"], with: :${with}, partition: "k"}]]')
				assert !recs.starts_with('ERR '), recs
				assert cols == recs, '${lname} ${with} on ${workers} cores: the columns answer differently from the records across the chunk boundaries'
			}
		}
		g_fused_workers = 0
	}
}

// cx-platform-store#30 / cx-core-code#168: a column kernel reads its input list's kind from the
// head name, so a shaped record list passed to fill and drop-missing keeps its columns: no
// records-as-maps twin is built (each such twin cost 2.6 GB at the row's 1e7 rows).
fn test_the_column_kernels_leave_their_input_list_in_columns() {
	ch := cx.chunk_over(['g', 'v'], [cx.column_of_ints([i64(1), 2, 3]),
		cx.column_of_floats([0.5, 1.5, 2.5])], 3) or { panic('chunk') }
	for name in [seq_marker_name, arr_marker_name] {
		v := cx.mk_shaped_record_list(name, cx.list_of_chunks([ch]))
		opts := cx.mk_map([cx.mk_entry('with', cx.mk_atom('forward') or { panic(err) })])
		before := g_table_column_runs
		_ := table_fill([v, opts]) or { panic(err) }
		_ := table_drop_missing([v]) or { panic(err) }
		assert g_table_column_runs == before + 2, '${name}: a column kernel did not answer'
		assert !v.shaped_list_twin_built(), '${name}: a column kernel built the records-as-maps twin'
	}
}

// cx-core-data#83 row 5 / cx-platform-store#36: a program's get-doc lifts the document onto the
// program's value model (codec_program_value). A shaped record list whose columns are all scalar
// holds no native collection — every record is a map of scalars — so the lift answers it by
// identity and builds no records-as-maps twin (a 1e6-row table read from the store spent ~0.3 s
// and the twin's memory on it).
fn test_the_program_value_lift_leaves_a_scalar_list_in_columns() {
	ch := cx.chunk_over(['g', 'v'], [cx.column_of_ints([i64(1), 2, 3]),
		cx.column_of_floats([0.5, 1.5, 2.5])], 3) or { panic('chunk') }
	for name in [seq_marker_name, arr_marker_name] {
		v := cx.mk_shaped_record_list(name, cx.list_of_chunks([ch]))
		doc := cx.mk_map([cx.mk_entry('name', cx.mk_string('t')),
			cx.mk_entry('rows', v)])
		got := codec_program_value(doc)
		alone := codec_program_value(v)
		assert !v.shaped_list_twin_built(), '${name}: the lift built the records-as-maps twin'
		assert alone.shaped_record_list() != none, '${name}: the list lifted alone left its columns'
		want := cx.cx_node_canonical(doc) or { panic(err) }
		assert cx.cx_node_canonical(got) or { panic(err) } == want, '${name}: the lift changed the document'
	}
}

// an as-of join answers each left row's match — the right row of its `by:` group whose `on:` key is
// the greatest at or before its own, the last in right order among equal keys (table.md §5.3) — as
// a walk over every right row finds it, on groups of two hundred rows with repeated keys: the verb
// finds the match by halving its ordered group (cx-core-code#167).
fn test_an_asof_join_answers_the_walk_over_large_groups() {
	caps_set_all()
	effects_trace_disable()
	gs := ['a', 'b', 'c', 'd', 'e']
	mut l := []string{}
	for i in 0 .. 1500 {
		l << '{g: ${gs[i % 5]}, t: ${(i * 37) % 1000}}'
	}
	mut r := []string{}
	for k, x in gs {
		r << '{g: ${x}, t: -1, y: ${-1 - k}}'
	}
	for i in 0 .. 1000 {
		r << '{g: ${gs[(i * 7) % 5]}, t: ${(i * 53) % 700}, y: ${i}}'
	}
	walk := '[?for [in \$a \$l] [yield [?let [= \$c [?for [in \$b \$r] [where [= \$b.g \$a.g]] [where [<= \$b.t \$a.t]] [yield \$b]]] [= \$m [\$max \$c/t]] [= \$ys [?for [in \$b \$c] [where [= \$b.t \$m]] [yield \$b.y]]] [\$nth \$ys [\$count \$ys]]]]]'
	prog := "[?lib 'cx-stdlib/table' as=table]\n[?let [= \$l (${l.join(', ')})]\n      [= \$r (${r.join(', ')})]\n      [= \$got [?for [in \$x [\$table:asof-join \$l \$r {on: \"t\", by: \"g\"}]] [yield \$x.y]]]\n      [= \$want ${walk}]\n  ([\$count \$got], [= \$got \$want])]"
	assert table_eval(prog).trim_space() == '(1500, true)'
}

// cx-core-code#165 (table.md §3.2, §8): unpivot over a shaped record list is read from its columns —
// each answer chunk the source chunk's index columns, the column's name, and its cells — and answers,
// byte for byte, what unpivot answers over the same rows as a list of maps: column-major, a row that
// lacks an `on` column giving no record for it (w), a null cell kept (v), an index column a row lacks
// absent in its records (w as the index), `on:` absent (every column but the index, in order),
// named in any order, naming a column no row has, and renamed variable: / value: columns.
fn test_unpivot_over_columns_answers_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-unpivot-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut csv := ['g,t,v']
	mut lit := []string{}
	for i in 0 .. table_shaped_rows {
		v := if i % 4 == 1 { '' } else { '${(i * 37) % 23}' }
		csv << '${table_g3[i % 3]},${i},${v}'
		vv := if v == '' { 'null' } else { v }
		w := if i % 5 == 0 { '' } else { ', w: ${i % 7}' }
		lit << '{g: ${table_g3[i % 3]}, t: ${i}, v: ${vv}${w}}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$d [?for [in \$r \$x] [= \$t [cast \$r.t :int]] [yield [?if [= [% \$t 5] 0] [then {g: \$r.g, t: \$t, v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]]}] [else {g: \$r.g, t: \$t, v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [% \$t 7]}]]]]]"
	for q in ['{index: "g"}', '{index: ["g", "t"]}', '{index: ["t", "g"], on: ["w", "v"]}',
		'{on: ["v", "w"]}', '{}', '{index: "w", on: ["v", "g"]}', '{index: "g", on: ["nope", "t"]}',
		'{index: "g", on: ["w"], variable: "col", value: "cell"}', '{index: ["g", "nope"], on: ["t"]}'] {
		before := g_table_column_runs
		shaped := table_eval(libs +
			"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:unpivot \$d ${q}]]")
		ran := g_table_column_runs > before
		maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n  [\$table:unpivot \$d ${q}]]')
		assert !maps.starts_with('ERR '), '${q}: ${maps}'
		assert shaped == maps, '${q}: the columns answer differently from the maps:\n${shaped}\n${maps}'
		assert ran, '${q}: the column kernel did not answer'
	}
	// the refusals are the records' (CXER7601), read before any column
	for q in ['{index: "g", variable: "g"}', '{index: "g", variable: "x", value: "x"}'] {
		shaped := table_eval(libs +
			"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:unpivot \$d ${q}]]")
		maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n      [= \$z 0]\n  [\$table:unpivot \$d ${q}]]')
		assert shaped == maps, '${q}: the refusal differs:\n${shaped}\n${maps}'
		assert shaped.contains('CXER7601'), '${q}: ${shaped}'
	}
}

// cx-core-code#165 (table.md §3.2): unpivot over a list of three chunks answers each `on` column's
// records over every chunk in table order before the next column's, an array kept an array, as the
// records answer.
fn test_unpivot_over_columns_crosses_chunks_in_table_order() {
	dir := os.join_path(os.temp_dir(), 'cx-table-unpivot2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	n := 2 * cx.chunk_rows_max + 1000
	mut csv := ['k,a,b']
	for i in 0 .. n {
		csv << '${i % 11},${i},${i % 3}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: [cast \$r.b :int]}]]]"
	before := g_table_column_runs
	got := table_eval(libs +
		'[?let ${load}\n      [= \$u [\$table:unpivot \$d {index: "k"}]]\n  ([\$count \$u], [\$nth \$u 1], [\$nth \$u ${n}], [\$nth \$u ${n + 1}], [\$nth \$u ${2 * n}], [\$nth \$u ${cx.chunk_rows_max + 1}])]')
	assert g_table_column_runs > before, 'the column kernel did not answer'
	want := '(${2 * n}, {k: 0, variable: a, value: 0}, {k: ${(n - 1) % 11}, variable: a, value: ${n - 1}}, {k: 0, variable: b, value: 0}, {k: ${(n - 1) % 11}, variable: b, value: ${(n - 1) % 3}}, {k: ${cx.chunk_rows_max % 11}, variable: a, value: ${cx.chunk_rows_max}})'
	assert got == want, '\n${got}\n${want}'
}

// cx-core-code#165 (table.md §3.1, §2.3, §8): pivot over a shaped record list is read from its
// columns — each row's index value and column value found once, each pair's cells aggregated in row
// order — and answers, byte for byte, what pivot answers over the same rows as a list of maps: one
// record per index value in first-appearance order, the column values' keys in their first
// appearance in the whole table (a value first seen late), a pair no row fills absent, :sum over
// floats and over ints, :count, :first, :last, no agg: over unique pairs, the duplicate pair's
// refusal (CXER7602), and an index of two columns (read from the records).
fn test_pivot_over_columns_answers_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-pivot-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ks := ['b', 'a', 'c']
	mut csv := ['g,k,v,n,u']
	mut lit := []string{}
	for i in 0 .. table_shaped_rows {
		g := (i * 7) % 5 + 10
		k := if i == table_shaped_rows - 2 { 'late' } else { ks[(i / 2) % 3] }
		v := f64((i * 37) % 23) / 8.0 + 0.1
		csv << '${g},${k},${v},${i % 9},${i}'
		lit << '{g: ${g}, k: "${k}", v: ${v}e0, n: ${i % 9}, u: ${i}}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], k: \$r.k, v: [cast \$r.v :float], n: [cast \$r.n :int], u: [cast \$r.u :int]}]]]"
	cases := {
		'{index: "g", columns: "k", values: "v", agg: :sum}':          true
		'{index: ["g"], columns: "k", values: "n", agg: :sum}':        true
		'{index: "g", columns: "k", values: "v", agg: :count}':        true
		'{index: "g", columns: "k", values: "v", agg: :first}':        true
		'{index: "g", columns: "k", values: "n", agg: :last}':         true
		'{index: "u", columns: "k", values: "v"}':                     true
		'{index: ["g", "n"], columns: "k", values: "v", agg: :sum}':   false
	}
	for q, kernel in cases {
		before := g_table_column_runs
		shaped := table_eval(libs +
			"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:pivot \$d ${q}]]")
		ran := g_table_column_runs > before
		maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n  [\$table:pivot \$d ${q}]]')
		assert !maps.starts_with('ERR '), '${q}: ${maps}'
		assert shaped == maps, '${q}: the columns answer differently from the maps:\n${shaped}\n${maps}'
		assert ran == kernel, '${q}: the column kernel answered ${ran}, not ${kernel}'
	}
	q := '{index: "g", columns: "k", values: "v"}'
	shaped := table_eval(libs +
		"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  [\$table:pivot \$d ${q}]]")
	maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n      [= \$z 0]\n  [\$table:pivot \$d ${q}]]')
	assert shaped == maps, 'the duplicate pair refuses differently:\n${shaped}\n${maps}'
	assert shaped.contains('CXER7602'), shaped
}

// cx-core-code#165 (table.md §3.1): pivot over a list of three chunks sums each (index, column)
// pair's int cells over every chunk, the index values in first-appearance order, as a sum in row
// order answers.
fn test_pivot_over_columns_sums_across_chunks() {
	dir := os.join_path(os.temp_dir(), 'cx-table-pivot2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	n := 2 * cx.chunk_rows_max + 1000
	mut csv := ['g,k,v']
	mut sums := map[string]i64{}
	for i in 0 .. n {
		g := 1000 - (i % 13)
		k := 'c${i % 4}'
		csv << '${g},${k},${i}'
		sums['${g}/${k}'] += i64(i)
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], k: \$r.k, v: [cast \$r.v :int]}]]]"
	before := g_table_column_runs
	got := table_eval(libs +
		'[?let ${load}\n      [= \$p [\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]]\n  ([\$count \$p], [\$nth \$p 1], [\$nth \$p 13])]')
	assert g_table_column_runs > before, 'the column kernel did not answer'
	want := '(13, {g: 1000, c0: ${sums['1000/c0']}, c1: ${sums['1000/c1']}, c2: ${sums['1000/c2']}, c3: ${sums['1000/c3']}}, {g: 988, c0: ${sums['988/c0']}, c1: ${sums['988/c1']}, c2: ${sums['988/c2']}, c3: ${sums['988/c3']}})'
	assert got == want, '\n${got}\n${want}'
}

// columnar.md §4.4 (cx-core-code#165): `csv:rows` fills chunks, not maps, whether its rows are
// bound first (`[= $x [$csv:rows …]] [in $r $x]`) or written in place as the comprehension's
// source (`[in $r [$csv:rows …]]`): the in-place load collects into a shaped record list, so pivot
// and unpivot over it run their column kernels and answer as over the bound load; a filter after
// the source collects the same way; a file that does not open answers the open's [err] in both
// forms; and a [take] (a bound the walker evaluates before the source) answers as the bound form.
fn test_a_reader_written_in_place_collects_as_through_a_binding() {
	dir := os.join_path(os.temp_dir(), 'cx-table-inline-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ks := ['b', 'a', 'c']
	mut csv := ['g,k,v,w']
	for i in 0 .. table_shaped_rows {
		csv << '${(i * 7) % 5 + 10},${ks[(i / 2) % 3]},${f64((i * 37) % 23) / 8.0 + 0.1},${i % 4}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	open := "[\$csv:rows [\$io:open '${path}' \"r\"]]"
	missing := "[\$csv:rows [\$io:open '${os.join_path(dir, 'none.csv')}' \"r\"]]"
	rec := '[yield {g: [cast \$r.g :int], k: \$r.k, v: [cast \$r.v :float], w: [cast \$r.w :float]}]'
	cases := {
		'pivot':  ['', '[\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]', 'true']
		'unpiv':  ['', '[\$table:unpivot \$d {index: ["g", "k"]}]', 'true']
		'filter': ['[where [!= \$r.k "a"]] ', '[\$table:pivot \$d {index: "g", columns: "k", values: "w", agg: :count}]',
			'true']
		'take':   ['[take 7] ', '[\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]', 'false']
	}
	for name, c in cases {
		bound := table_eval(libs +
			"[?let [= \$x ${open}]\n      [= \$d [?for [in \$r \$x] ${c[0]}${rec}]]\n  ${c[1]}]")
		assert !bound.starts_with('ERR '), '${name}: ${bound}'
		before := g_table_column_runs
		inline := table_eval(libs + "[?let [= \$d [?for [in \$r ${open}] ${c[0]}${rec}]]\n  ${c[1]}]")
		ran := g_table_column_runs > before
		assert inline == bound, '${name}: in place answers differently from bound:\n${inline}\n${bound}'
		assert ran == (c[2] == 'true'), '${name}: the column kernel answered ${ran}'
	}
	bound := table_eval(libs + "[?let [= \$x ${missing}]\n      [= \$d [?for [in \$r \$x] ${rec}]]\n  \$d]")
	inline := table_eval(libs + "[?let [= \$d [?for [in \$r ${missing}] ${rec}]]\n  \$d]")
	// the [err] is the open's, at the open's place in each text (line 4, columns 37 and 24)
	assert inline.replace(" at='4:37'", '') == bound.replace(" at='4:24'", ''), 'a file that does not open answers differently in place:\n${inline}\n${bound}'
	assert inline.starts_with('[err code=cx-err:CXER3401 '), inline
}

// table.md §3.1 (cx-core-code#165): pivot aggregates each (index, column) pair's values in row
// order — over a shaped record list of three chunks and 500 index values, the pairs split among 1, 2
// and 3 workers (one a chunk) answer alike; a float :sum whose value depends on the order of its
// terms (each pair holds runs of 1e16, 1 and -1e16, whose row-order sum is 0) is the row-order sum;
// an int :sum is exact; and :first and :last answer the pair's first and last rows.
fn test_pivot_over_columns_folds_in_row_order_on_every_worker_count() {
	dir := os.join_path(os.temp_dir(), 'cx-table-pivot3-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	n := 2 * cx.chunk_rows_max + 3000
	mut csv := ['g,k,f,v']
	mut sums := map[string]i64{}
	mut first := map[string]i64{}
	mut last := map[string]i64{}
	for i in 0 .. n {
		g := 5000 - ((i / 3) * 7919) % 500
		k := 'c${(i / 3) % 3}'
		f := match i % 3 {
			0 { '1e16' }
			1 { '1' }
			else { '-1e16' }
		}
		v := i64(i) * 1000003 % 997 - 400
		csv << '${g},${k},${f},${v}'
		key := '${g}/${k}'
		sums[key] += v
		if key !in first {
			first[key] = v
		}
		last[key] = v
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], k: \$r.k, f: [cast \$r.f :float], v: [cast \$r.v :int]}]]]"
	mut one := map[string]string{}
	for w in [1, 2, 3] {
		g_fused_workers = w
		for q in ['{index: "g", columns: "k", values: "f", agg: :sum}', '{index: "g", columns: "k", values: "v", agg: :sum}',
			'{index: "g", columns: "k", values: "v", agg: :first}', '{index: "g", columns: "k", values: "v", agg: :last}'] {
			before := g_table_column_runs
			got := table_eval(libs + '[?let ${load}\n  [\$table:pivot \$d ${q}]]')
			assert g_table_column_runs > before, '${q} on ${w} workers: the column kernel did not answer'
			assert !got.starts_with('ERR '), got
			if w == 1 {
				one[q] = got
			} else {
				assert got == one[q], '${q}: ${w} workers answer differently from one'
			}
		}
	}
	// the first rows' pair (g 5000) and its cells, against the rows read in order here
	g_fused_workers = 3
	got := table_eval(libs +
		'[?let ${load}\n      [= \$s [\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]]\n      [= \$a [\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :first}]]\n      [= \$z [\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :last}]]\n      [= \$f [\$table:pivot \$d {index: "g", columns: "k", values: "f", agg: :sum}]]\n  ([\$nth \$s 1], [\$nth \$a 1], [\$nth \$z 1], [= [\$nth \$f 1]/c0 0.0], [\$count \$s])]')
	want := '({g: 5000, c0: ${sums['5000/c0']}, c1: ${sums['5000/c1']}, c2: ${sums['5000/c2']}}, {g: 5000, c0: ${first['5000/c0']}, c1: ${first['5000/c1']}, c2: ${first['5000/c2']}}, {g: 5000, c0: ${last['5000/c0']}, c1: ${last['5000/c1']}, c2: ${last['5000/c2']}}, true, 500)'
	assert got == want, '\n${got}\n${want}'
}

// table.md §4.1, §4.3 (cx-core-code#166): rolling with a count size and rank over a shaped record
// list of two chunks read its columns and answer what they answer over the same records as a list
// of maps: partitions of ints and of strings, and none (one partition of both chunks' rows, sorted
// across them); a table order, an int order and a float order (ties, -0.0 beside 0.0,
// descending); every rank method and every aggregate the column kernel takes, an int :sum among
// them. An aggregate, a :mean of ints or an order outside its reading leaves the answer to the
// records. On 1 and 2 workers the column kernels answer alike.
fn test_rolling_and_rank_over_columns_answer_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-window-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	n := cx.chunk_rows_max + 5000
	mut csv := ['g,k,o,f,u']
	mut lit := []string{}
	for i in 0 .. n {
		g := 5000 - ((i / 3) * 7919) % 500
		k := 'k${(i * 31) % 97}'
		o := (i * 7919) % 1000 - 500
		f := if i % 5 == 0 { -0.0 } else { f64((i * 37) % 23) / 8.0 - 1.0 }
		fs := if i % 5 == 0 { '-0.0' } else { '${f}' }
		csv << '${g},${k},${o},${fs},${i}'
		lit << '{g: ${g}, k: "${k}", o: ${o}, f: ${fs}e0, u: ${i}}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], k: \$r.k, o: [cast \$r.o :int], f: [cast \$r.f :float], u: [cast \$r.u :int]}]]]"
	cases := {
		'[\$table:rolling \$d "u" {size: 3, agg: :sum, as: "m", partition: "k", order: "f"}]':        true
		'[\$table:rolling \$d "o" {size: 2, agg: :mean, as: "m", partition: "k"}]':                   false
		'[\$table:rank \$d {order: "f", method: :min, as: "r", partition: "k", descending: true}]':   true
		'[\$table:rolling \$d "f" {size: 5, agg: :mean, as: "m", partition: "g"}]':                   true
		'[\$table:rolling \$d "f" {size: 3, agg: :sum, as: "m", partition: "g", order: "o"}]':        true
		'[\$table:rolling \$d "f" {size: 4, agg: :count, as: "m", partition: ["g"], order: "f", descending: true}]': true
		'[\$table:rolling \$d "f" {size: 2, agg: :mean, as: "m", nulls: :skip}]':                    true
		'[\$table:rolling \$d "f" {size: 3, agg: :max, as: "m", partition: "g"}]':                   false
		'[\$table:rank \$d {order: "f", method: :min, as: "r", partition: "g"}]':                    true
		'[\$table:rank \$d {order: ["f"], method: :dense, as: "r", partition: "g", descending: true}]': true
		'[\$table:rank \$d {order: "o", as: "r", partition: "g"}]':                                   true
		'[\$table:rank \$d {order: "f", method: :min, as: "r"}]':                                     true
		'[\$table:rank \$d {order: ["f", "o"], as: "r", partition: "g"}]':                            false
	}
	qs := cases.keys()
	mut want_runs := 0
	for _, k in cases {
		if k {
			want_runs++
		}
	}
	tuple := '(' + qs.join(',\n   ') + ')'
	maps := table_eval(libs + '[?let [= \$d (${lit.join(', ')})]\n  ${tuple}]')
	assert !maps.starts_with('ERR '), maps#[..400]
	mut one := ''
	for w in [1, 2] {
		g_fused_workers = w
		before := g_table_column_runs
		shaped := table_eval(libs + '[?let ${load}\n  ${tuple}]')
		assert int(g_table_column_runs - before) == want_runs, 'on ${w} workers the column kernels answered ${g_table_column_runs - before} of ${want_runs} verbs'
		if shaped != maps {
			sp := shaped.split('}, {')
			mp := maps.split('}, {')
			mut at := 0
			for at < sp.len && at < mp.len && sp[at] == mp[at] {
				at++
			}
			assert false, 'on ${w} workers the columns answer differently from the maps at record ${at}:\n${sp#[at..at + 2]}\n${mp#[at..at + 2]}'
		}
		if w == 1 {
			one = shaped
		} else {
			assert shaped == one, '${w} workers answer differently from one'
		}
	}
}

// table.md §4.1, §4.3 (cx-core-code#166), over the columns: a count window holds the row and the
// size - 1 rows before it in its partition, so a partition's first size - 1 rows read null; a
// window's :mean is its cells summed in row order over the size; rank :min gives tied rows the
// lowest position, :dense consecutive ranks, :ordinal the position with ties in table order.
fn test_rolling_and_rank_over_columns_answer_the_spec_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-table-window2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, 'g,v\n1,4.0\n2,1.0\n1,2.0\n1,4.0\n2,0.5\n1,1.0\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], v: [cast \$r.v :float]}]]]"
	for q, want in {
		'[\$table:rolling \$d "v" {size: 2, agg: :mean, as: "m", partition: "g"}]': '({g: 1, v: 4.0e0, m: null}, {g: 2, v: 1.0e0, m: null}, {g: 1, v: 2.0e0, m: 3.0e0}, {g: 1, v: 4.0e0, m: 3.0e0}, {g: 2, v: 5.0e-1, m: 7.5e-1}, {g: 1, v: 1.0e0, m: 2.5e0})'
		'[\$table:rank \$d {order: "v", method: :min, as: "r", partition: "g"}]':    '({g: 1, v: 4.0e0, r: 3}, {g: 2, v: 1.0e0, r: 2}, {g: 1, v: 2.0e0, r: 2}, {g: 1, v: 4.0e0, r: 3}, {g: 2, v: 5.0e-1, r: 1}, {g: 1, v: 1.0e0, r: 1})'
		'[\$table:rank \$d {order: "v", method: :dense, as: "r", partition: "g"}]':  '({g: 1, v: 4.0e0, r: 3}, {g: 2, v: 1.0e0, r: 2}, {g: 1, v: 2.0e0, r: 2}, {g: 1, v: 4.0e0, r: 3}, {g: 2, v: 5.0e-1, r: 1}, {g: 1, v: 1.0e0, r: 1})'
		'[\$table:rank \$d {order: "v", as: "r", partition: "g"}]':                  '({g: 1, v: 4.0e0, r: 3}, {g: 2, v: 1.0e0, r: 2}, {g: 1, v: 2.0e0, r: 2}, {g: 1, v: 4.0e0, r: 4}, {g: 2, v: 5.0e-1, r: 1}, {g: 1, v: 1.0e0, r: 1})'
	} {
		before := g_table_column_runs
		got := table_eval(libs + '[?let ${load}\n  ${q}]')
		assert g_table_column_runs > before, '${q}: the column kernel did not answer'
		assert got == want, '${q}:\n${got}\n${want}'
	}
}

// table.md §8 (cx-core-code#165–#168, "a conformance corpus through both paths"): every case of
// conformance/stdlib/table.cxd answers as written when every table a verb takes is read as the
// shaped record list of its records — the column kernels where their reading holds, the records
// where it does not — as test_the_table_corpus_answers_as_written proves it over the lists of maps.
fn test_the_table_corpus_answers_as_written_over_shaped_lists() {
	caps_set_all()
	effects_trace_disable()
	cases := table_corpus()
	assert cases.len >= 60
	g_table_shape_inputs = true
	defer {
		g_table_shape_inputs = false
	}
	before := g_table_column_runs
	shaped_before := g_table_shaped_inputs
	mut bad := []string{}
	for c in cases {
		got := table_eval(c.src).trim_space()
		if c.err != '' {
			if !got.contains(c.err) {
				bad << '${c.id}: expected ${c.err}, got ${got}'
			}
		} else if got != c.out {
			bad << '${c.id}:\n  expected ${c.out}\n  got      ${got}'
		}
	}
	assert bad.len == 0, bad.join('\n')
	assert g_table_shaped_inputs > shaped_before, 'no corpus table was read as a shaped record list'
	assert g_table_column_runs > before, 'no column kernel answered a corpus case (${g_table_shaped_inputs - shaped_before} tables shaped)'
}

// table.md §5.3 (cx-core-code#167): the as-of join of two shaped record lists (a left side of two
// chunks) reads their columns and answers what it answers over the same records as lists of maps —
// by an int column of a wide span (numbered through a map: one group is 7,000,000,007) and one of
// a narrow span (a slot table), by a string column and with no by:; datetimes compared as instants; right rows tied on their instant (the last in right order matches), left
// rows before every right row of their group and groups the right lacks (the left record
// unchanged), a right column the left also has (written with suffix:), on: as a map of two names.
// A tolerance: leaves the answer to the records. On 1 and 2 workers the column kernel answers alike.
fn test_asof_join_over_columns_answers_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-asof-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	n := cx.chunk_rows_max + 4000
	mut lcsv := ['g,k,ts,v']
	mut llit := []string{}
	for i in 0 .. n {
		g := if (i * 7919) % 300 == 7 { i64(7_000_000_007) } else { i64((i * 7919) % 300) }
		k := 'k${(i * 31) % 41}'
		s := int((i64(i) * 104729) % 86400)
		ts := if i % 11 == 0 {
			'2023-12-31T23:59:${s % 60:02}Z'
		} else {
			'2024-01-01T${s / 3600:02}:${(s / 60) % 60:02}:${s % 60:02}Z'
		}
		lcsv << '${g},${k},${ts},${i % 13}'
		llit << '{g: ${g}, k: "${k}", ts: [\$time:parse-datetime "${ts}"], v: ${i % 13}}'
	}
	mut rcsv := ['g,k,t2,ts,q,v']
	mut rlit := []string{}
	for i in 0 .. 9000 {
		g := if (i * 37) % 280 == 7 { i64(7_000_000_007) } else { i64((i * 37) % 280) }
		k := 'k${(i * 7) % 39}'
		s := 3600 + ((i * 7907) % 1300) * 60 // 01:00 .. 22:39: every right time of day parses
		ts := '2024-01-01T${s / 3600:02}:${(s / 60) % 60:02}:${s % 60:02}Z'
		rcsv << '${g},${k},${ts},${ts},${i},${i % 5}'
		rlit << '{g: ${g}, k: "${k}", t2: [\$time:parse-datetime "${ts}"], ts: [\$time:parse-datetime "${ts}"], q: ${i}, v: ${i % 5}}'
	}
	lpath := os.join_path(dir, 'left.csv')
	rpath := os.join_path(dir, 'right.csv')
	os.write_file(lpath, lcsv.join('\n') + '\n') or { panic(err) }
	os.write_file(rpath, rcsv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/time' as=time]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$l [?for [in \$r [\$csv:rows [\$io:open '${lpath}' \"r\"]]] [yield {g: [cast \$r.g :int], k: \$r.k, ts: [\$time:parse-datetime \$r.ts], v: [cast \$r.v :int]}]]]\n      [= \$y [?for [in \$r [\$csv:rows [\$io:open '${rpath}' \"r\"]]] [yield {g: [cast \$r.g :int], k: \$r.k, t2: [\$time:parse-datetime \$r.t2], ts: [\$time:parse-datetime \$r.ts], q: [cast \$r.q :int], v: [cast \$r.v :int]}]]]"
	cases := {
		'[\$table:asof-join \$l \$y {on: "ts", by: "g"}]':                                 true
		'[\$table:asof-join \$l \$y {on: "ts", by: "v"}]':                                 true
		'[\$table:asof-join \$l \$y {on: "ts", by: ["k"], suffix: "_r"}]':                 true
		'[\$table:asof-join \$l \$y {on: {left: "ts", right: "t2"}}]':                      true
		'[\$table:asof-join \$l \$y {on: "ts", by: "g", tolerance: 30m}]':                 false
	}
	qs := cases.keys()
	mut want_runs := 0
	for _, k in cases {
		if k {
			want_runs++
		}
	}
	tuple := '(' + qs.join(',\n   ') + ')'
	maps := table_eval(libs + '[?let [= \$l (${llit.join(', ')})]\n      [= \$y (${rlit.join(', ')})]\n  ${tuple}]')
	assert !maps.starts_with('ERR '), maps#[..400]
	mut one := ''
	for w in [1, 2] {
		g_fused_workers = w
		before := g_table_column_runs
		shaped := table_eval(libs + '[?let ${load}\n  ${tuple}]')
		assert int(g_table_column_runs - before) == want_runs, 'on ${w} workers the column kernel answered ${g_table_column_runs - before} of ${want_runs} joins'
		if shaped != maps {
			sp := shaped.split('}, {')
			mp := maps.split('}, {')
			mut at := 0
			for at < sp.len && at < mp.len && sp[at] == mp[at] {
				at++
			}
			assert false, 'on ${w} workers the columns answer differently from the maps at record ${at}:\n${sp#[at..at + 2]}\n${mp#[at..at + 2]}'
		}
		if w == 1 {
			one = shaped
		} else {
			assert shaped == one, '${w} workers answer differently from one'
		}
	}
}

// cx-core-code#167 (table.md §5.2): resample over a shaped record list reads its columns — each
// row's bucket from its on: instant, its partition from one int column, each bucket's :mean summed
// in row order and its :count — and answers the records resample answers over the same rows as
// maps: the partitions in first-appearance order, each one's buckets in time order, the bucket
// start in the instant's own form. Rows out of time order, a partition seen again after others,
// buckets of one hour and of a day; on 1 and 2 workers alike. The other readings (a fill rule, an
// aggregate other than :mean and :count, a partition of strings or of a span too wide) are the
// records' answers.
fn test_resample_over_columns_answers_as_over_maps() {
	dir := os.join_path(os.temp_dir(), 'cx-table-resample-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	n := cx.chunk_rows_max + 4000
	mut csv := ['g,g2,k,ts,v,w']
	mut lit := []string{}
	for i in 0 .. n {
		g := i64((i * 7919) % 300)
		g2 := if i % 997 == 5 { i64(7_000_000_007) } else { g }
		k := 'k${(i * 31) % 41}'
		s := int((i64(i) * 104729) % 86400)
		ts := if i % 11 == 0 {
			'2023-12-31T${s / 3600:02}:${(s / 60) % 60:02}:${s % 60:02}Z'
		} else if i % 13 == 0 {
			'2024-01-02T${s / 3600:02}:${(s / 60) % 60:02}:${s % 60:02}Z'
		} else {
			'2024-01-01T${s / 3600:02}:${(s / 60) % 60:02}:${s % 60:02}Z'
		}
		v := '${(i * 37) % 1000}.${(i * 13) % 100:02}'
		csv << '${g},${g2},${k},${ts},${v},${i % 9}'
		lit << '{g: ${g}, g2: ${g2}, k: "${k}", ts: [\$time:parse-datetime "${ts}"], v: [cast "${v}" :float], w: ${i % 9}}'
	}
	path := os.join_path(dir, 't.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/time' as=time]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$l [?for [in \$r [\$csv:rows [\$io:open '${path}' \"r\"]]] [yield {g: [cast \$r.g :int], g2: [cast \$r.g2 :int], k: \$r.k, ts: [\$time:parse-datetime \$r.ts], v: [cast \$r.v :float], w: [cast \$r.w :int]}]]]"
	cases := {
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {v: :mean}, partition: "g"}]':                true
		'[\$table:resample \$l {on: "ts", every: 24h, agg: {v: :mean, w: :count}, partition: ["g"]}]': true
		'[\$table:resample \$l {on: "ts", every: 15m, agg: {w: :count, v: :mean}}]':                  true
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {v: :sum}, partition: "g"}]':                false
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {v: :mean}, fill: :forward}]':              false
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {v: :mean}, partition: "k"}]':              false
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {v: :mean}, partition: "g2"}]':             false
		'[\$table:resample \$l {on: "ts", every: 1h, agg: {w: :mean}, partition: "g"}]':              false
	}
	qs := cases.keys()
	mut want_runs := 0
	for _, k in cases {
		if k {
			want_runs++
		}
	}
	tuple := '(' + qs.join(',\n   ') + ')'
	maps := table_eval(libs + '[?let [= \$l (${lit.join(', ')})]\n  ${tuple}]')
	assert !maps.starts_with('ERR '), maps#[..400]
	mut one := ''
	for w in [1, 2] {
		g_fused_workers = w
		before := g_table_column_runs
		shaped := table_eval(libs + '[?let ${load}\n  ${tuple}]')
		assert int(g_table_column_runs - before) == want_runs, 'on ${w} workers the column kernel answered ${g_table_column_runs - before} of ${want_runs} resamples'
		if shaped != maps {
			sp := shaped.split('}, {')
			mp := maps.split('}, {')
			mut at := 0
			for at < sp.len && at < mp.len && sp[at] == mp[at] {
				at++
			}
			assert false, 'on ${w} workers the columns answer differently from the maps at record ${at}:\n${sp#[at..at + 2]}\n${mp#[at..at + 2]}'
		}
		if w == 1 {
			one = shaped
		} else {
			assert shaped == one, '${w} workers answer differently from one'
		}
	}
}

// columnar.md §4.3 (cx-core-data#83 row 5): "a [yield] whose records share a shape" is a builder —
// a comprehension whose first generator walks a shaped record list (here a csv:rows load) and
// yields records collects them into a shaped record list, not a list of maps: pivot over it runs
// its column kernel, and it answers as over the same comprehension walked over maps (a range's
// indices into the load). So it holds whether the yield is a new record, a filtered one, or either
// a new record or the source's own record ([?if]); a yield of scalars answers the plain list.
fn test_a_yield_of_records_over_a_shaped_list_collects_into_a_shaped_list() {
	dir := os.join_path(os.temp_dir(), 'cx-table-yield-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ks := ['b', 'a', 'c']
	mut csv := ['g,k,v,w']
	for i in 0 .. table_shaped_rows {
		csv << '${(i * 7) % 5 + 10},${ks[(i / 2) % 3]},${f64((i * 37) % 23) / 8.0 + 0.1},${i % 4}'
	}
	path := os.join_path(dir, 'rows.csv')
	os.write_file(path, csv.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	libs := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n"
	load := "[= \$x [?for [in \$r [\$csv:rows [\$io:open '${path}' \"r\"]]] [yield {g: [cast \$r.g :int], k: \$r.k, v: [cast \$r.v :float], w: [cast \$r.w :int]}]]]"
	piv := '[\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]'
	cases := {
		'new record': ['', '[yield {g: \$r.g, k: \$r.k, v: [+ \$r.v 1.0e0], w: \$r.w}]', 'true']
		'filtered':   ['[where [!= \$r.k "a"]] ', '[yield {g: \$r.g, k: \$r.k, v: \$r.v, w: [* \$r.w 2]}]', 'true']
		'if':         ['', '[yield [?if [= \$r.w 0] [then {g: \$r.g, k: \$r.k, v: [+ \$r.v 1.0e0], w: \$r.w}] [else \$r]]]', 'true']
		'scalars':    ['', '[yield \$r.v]', 'false']
	}
	for name, c in cases {
		over_maps := table_eval(libs + "[?let ${load}\n      [= \$d [?for [in \$i [\$range 1 [\$count \$x]]] [= \$r [\$nth \$x \$i]] ${c[0]}${c[1]}]]\n  \$d]")
		assert !over_maps.starts_with('ERR '), '${name}: ${over_maps}'
		over_list := table_eval(libs + "[?let ${load}\n      [= \$d [?for [in \$r \$x] ${c[0]}${c[1]}]]\n  \$d]")
		assert over_list == over_maps, '${name}: the yield over the shaped list answers differently from over maps:\n${over_list#[..300]}\n${over_maps#[..300]}'
		if c[2] != 'true' {
			continue
		}
		before := g_table_column_runs
		pl := table_eval(libs + "[?let ${load}\n      [= \$d [?for [in \$r \$x] ${c[0]}${c[1]}]]\n  ${piv}]")
		ran := g_table_column_runs > before
		pm := table_eval(libs + "[?let ${load}\n      [= \$d [?for [in \$i [\$range 1 [\$count \$x]]] [= \$r [\$nth \$x \$i]] ${c[0]}${c[1]}]]\n  ${piv}]")
		assert pl == pm, '${name}: pivot over the collected list answers differently from over maps:\n${pl}\n${pm}'
		assert ran, '${name}: the yield over a shaped record list did not collect into a shaped record list (pivot ran no column kernel)'
	}
}
