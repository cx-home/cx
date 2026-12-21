module code

import cx
import os

// fused_tolerant_read_test.v — https://github.com/cx-home/cx-core-code/issues/334: the store's
// SQL over a kept column list one row of which lacks a column it reads (cx-platform-store#118)
// writes that column's read absent-tolerant, [$map-get $o "F"], and SQL's IS NULL / IS NOT NULL as
// [not [$present X]] / [$present X]. On 1M rows these left the column engine for the walker
// (store-serve's strict report, box-1 ds334sr/sr2.out: ORDER BY F LIMIT 200 1.26 s, count(*) …
// IS NULL 0.65 s with every row carrying F, 1.27 s with one lacking it). Here every such statement
// answers as the walker does, byte for byte, and the pass takes it:
//   - an [order-by] key [$map-get $o "F"] over a column with absent and null cells ranks on the
//     heap of row places, absence sorting as a null does (keyed_lt: last in both directions);
//   - a [where] [$present X] / [not [$present X]], X the field or its tolerant read, keeps the
//     rows by the column's presence bits — a null cell is present.
// `$o.F` over a record without F refuses ('no member'): a presence test or a key of that form over
// a column with an absent cell stays the walker's, and answers its error.

const tr_rows = 30000

// tr_head writes the CSV and answers the head binding $os: a shaped record list (one key vector)
// of tr_rows records — every 9th lacks ka and kt (absent), every 7th has ka null, every 11th kt null
fn tr_head(dir string) string {
	return tr_head_n(dir, tr_rows, 'tr.csv')
}

// tr_head_n: tr_head over `rows` records written to `file` (the multi-chunk case's 140,000)
fn tr_head_n(dir string, rows int, file string) string {
	gs := ['pear', 'apple', 'fig', 'Apple', 'kiwi']
	mut o := ['id,g,ka,kt']
	for i in 1 .. rows + 1 {
		ka := if i % 9 == 0 { 'A' } else if i % 7 == 0 { '' } else { '${(i * 7919) % 1009}' }
		kt := if i % 11 == 0 { '' } else { 't${(i * 31) % 97}' }
		o << '${i},${gs[(i * 3) % gs.len]},${ka},${kt}'
	}
	path := os.join_path(dir, file)
	os.write_file(path, o.join('\n') + '\n') or { panic(err) }
	full := 'id: [cast \$r.id :int], g: \$r.g, ka: [?if [= \$r.ka ""] [then null] [else [cast \$r.ka :int]]], kt: [?if [= \$r.kt ""] [then null] [else \$r.kt]]'
	lack := 'id: [cast \$r.id :int], g: \$r.g'
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]" +
		' [= \$os [?to-array [?for [in \$r \$x] [yield [?if [= \$r.ka "A"] [then {${lack}}] [else {${full}}]]]]]] '
}

fn tr_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx-fused-tolerant-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn tr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn tr_same(name string, fused string, walk string) {
	if fused != walk {
		mut at := 0
		for at < fused.len && at < walk.len && fused[at] == walk[at] {
			at++
		}
		lo := if at > 120 { at - 120 } else { 0 }
		assert false, '${name}: from byte ${at} ${fused[lo..].limit(300)} differs from the walker\'s ${walk[lo..].limit(300)}'
	}
}

fn test_an_order_by_an_absent_tolerant_key_answers_from_the_place_heap_as_the_walker_does() {
	dir := tr_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	head := tr_head(dir)
	caps_set_all()
	effects_trace_disable()
	ka := '[\$map-get \$o "ka"]'
	kt := "[\$map-get \$o 'kt']"
	qs := {
		'int-asc':      '[?for [in \$o \$os] [order-by ${ka}] [take 200] [yield (\$o.id, ${ka})]]'
		'int-desc-id':  '[?for [in \$o \$os] [order-by ${ka} desc \$o.id] [drop 5] [take 60] [yield \$o.id]]'
		'text-id-desc': '[?for [in \$o \$os] [order-by ${kt} \$o.id desc] [take 90] [yield (\$o.id, ${kt})]]'
		'deep-nulls':   '[?for [in \$o \$os] [order-by ${ka} \$o.id] [drop ${tr_rows - 300}] [take 400] [yield (\$o.id, ${ka})]]'
		'where-first':  '[?for [in \$o \$os] [where [= \$o.g "fig"]] [order-by ${ka}] [take 50] [yield \$o.id]]'
		// the store's statement: SELECT ka FROM t ORDER BY ka LIMIT 200 over the tolerant read
		'store-shape':  '[?for [in \$o \$os] [order-by ${ka}] [take 200] [yield [row ka=[\$coalesce ${ka} null]]]]'
	}
	for name, q in qs {
		prog := head + '[?to-array ' + q + ']]'
		walk := tr_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		assert walk.len > 4, '${name}: no rows'
		r0 := g_fused_topn_runs
		fused := tr_eval(prog, false)
		tr_same(name, fused, walk)
		assert g_fused_topn_runs == r0 + 1, '${name}: the pass did not take an absent-tolerant key'
	}
	// `$o.ka` refuses a record without ka: the walker's answer, the pass declines
	prog := head + '[?to-array [?for [in \$o \$os] [order-by \$o.ka] [take 30] [yield \$o.id]]]]'
	walk := tr_eval(prog, true)
	assert walk.starts_with('ERR '), walk.limit(300)
	r0 := g_fused_topn_runs
	assert tr_eval(prog, false) == walk
	assert g_fused_topn_runs == r0, 'the pass took a strict member key over an absent cell'
}

fn test_a_presence_where_keeps_rows_by_the_presence_bits_as_the_walker_does() {
	dir := tr_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	head := tr_head(dir)
	caps_set_all()
	effects_trace_disable()
	base := head + '0]'
	tr_eval(base, false)
	b0 := g_fused_runs
	tr_eval(base, false)
	per_base := g_fused_runs - b0
	ka := '[\$map-get \$o "ka"]'
	// the store's count(*): the group's bound \$count (store_sql.v group_expr)
	cnt := '[group-by 0] [yield [row count=[\$coalesce \$count null]]]'
	qs := {
		// the store's count(*) … IS NULL / IS NOT NULL: a key of 0, one group
		'count-isnull-tol':    '[?for [in \$o \$os] [where [not [\$present ${ka}]]] ${cnt}]'
		'count-notnull-tol':   '[?for [in \$o \$os] [where [\$present ${ka}]] ${cnt}]'
		// every row carries g: IS NULL keeps none (no group), IS NOT NULL every row
		'count-isnull-full':   '[?for [in \$o \$os] [where [not [\$present \$o.g]]] ${cnt}]'
		'count-notnull-full':  '[?for [in \$o \$os] [where [\$present \$o.g]] ${cnt}]'
		// a null cell is present: kt null on every 11th row, absent on every 9th
		'count-isnull-kt':     '[?for [in \$o \$os] [where [not [\$present [\$map-get \$o "kt"]]]] ${cnt}]'
		'select-isnull':       '[?for [in \$o \$os] [where [not [\$present ${ka}]]] [yield \$o.id]]'
		'select-and-cmp':      '[?for [in \$o \$os] [where [\$present ${ka}]] [where [= \$o.g "kiwi"]] [yield \$o.id]]'
		'group-by-g-notnull':  '[?for [in \$o \$os] [where [\$present ${ka}]] [group-by \$o.g] [yield [row g=\$key n=\$count]]]'
		'order-where-isnull':  '[?for [in \$o \$os] [where [not [\$present ${ka}]]] [order-by \$o.id desc] [take 20] [yield \$o.id]]'
	}
	mut missed := []string{}
	for name, q in qs {
		prog := head + '[?to-array ' + q + ']]'
		walk := tr_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		r0 := g_fused_runs
		t0 := g_fused_topn_runs
		fused := tr_eval(prog, false)
		tr_same(name, fused, walk)
		if !(g_fused_runs - r0 > per_base || g_fused_topn_runs > t0) {
			missed << '${name} (runs +${g_fused_runs - r0}, base +${per_base})'
		}
	}
	assert missed.len == 0, 'no pass took the presence [where] of: ${missed.join(', ')}'
	// `[$present $o.ka]` refuses on a record without ka: the walker's error, the pass declines
	prog := head + '[?to-array [?for [in \$o \$os] [where [\$present \$o.ka]] [yield \$o.id]]]]'
	walk := tr_eval(prog, true)
	assert walk.starts_with('ERR '), walk.limit(300)
	assert tr_eval(prog, false) == walk
}

// the multi-chunk case: a head of tr_rows_mc records is three chunks of the shaped record list
// (cx.chunk_rows_max 65,536: 65,536 + 65,536 + 8,928), and every chunk holds absent (every 9th)
// and null (ka every 7th, kt every 11th) cells. The order-by and presence shapes answer as the
// walker does, byte for byte, with the pass taking each, at the default workers (g_fused_workers
// 0: fused_workers decides) and on one worker.
const tr_rows_mc = 140000

fn test_a_multi_chunk_head_answers_the_tolerant_shapes_as_the_walker_does_on_any_workers() {
	assert tr_rows_mc > 2 * cx.chunk_rows_max, 'the head is not three chunks'
	dir := tr_dir()
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	head := tr_head_n(dir, tr_rows_mc, 'tr-mc.csv')
	caps_set_all()
	effects_trace_disable()
	ka := '[\$map-get \$o "ka"]'
	cnt := '[group-by 0] [yield [row count=[\$coalesce \$count null]]]'
	topn := {
		'int-asc':     '[?for [in \$o \$os] [order-by ${ka}] [take 200] [yield (\$o.id, ${ka})]]'
		'int-desc-id': '[?for [in \$o \$os] [order-by ${ka} desc \$o.id] [drop 5] [take 60] [yield \$o.id]]'
		'deep-nulls':  '[?for [in \$o \$os] [order-by ${ka} \$o.id] [drop ${tr_rows_mc - 300}] [take 400] [yield (\$o.id, ${ka})]]'
	}
	pres := {
		'count-isnull-tol':   '[?for [in \$o \$os] [where [not [\$present ${ka}]]] ${cnt}]'
		'count-notnull-tol':  '[?for [in \$o \$os] [where [\$present ${ka}]] ${cnt}]'
		'select-isnull':      '[?for [in \$o \$os] [where [not [\$present ${ka}]]] [yield \$o.id]]'
		'order-where-isnull': '[?for [in \$o \$os] [where [not [\$present ${ka}]]] [order-by \$o.id desc] [take 20] [yield \$o.id]]'
	}
	mut walks := map[string]string{}
	for name, q in topn {
		walks[name] = tr_eval(head + '[?to-array ' + q + ']]', true)
	}
	for name, q in pres {
		walks[name] = tr_eval(head + '[?to-array ' + q + ']]', true)
	}
	for name, walk in walks {
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		assert walk.len > 4, '${name}: no rows'
	}
	mut missed := []string{}
	for w in [0, 1] {
		g_fused_workers = w
		base := head + '0]'
		tr_eval(base, false)
		b0 := g_fused_runs
		tr_eval(base, false)
		per_base := g_fused_runs - b0
		for name, q in topn {
			r0 := g_fused_topn_runs
			fused := tr_eval(head + '[?to-array ' + q + ']]', false)
			tr_same('${name} workers ${w}', fused, walks[name])
			if g_fused_topn_runs != r0 + 1 {
				missed << '${name} workers ${w} (topn +${g_fused_topn_runs - r0})'
			}
		}
		for name, q in pres {
			r0 := g_fused_runs
			t0 := g_fused_topn_runs
			fused := tr_eval(head + '[?to-array ' + q + ']]', false)
			tr_same('${name} workers ${w}', fused, walks[name])
			if !(g_fused_runs - r0 > per_base || g_fused_topn_runs > t0) {
				missed << '${name} workers ${w} (runs +${g_fused_runs - r0}, base +${per_base})'
			}
		}
	}
	assert missed.len == 0, 'no pass took the multi-chunk shape of: ${missed.join(', ')}'
}
