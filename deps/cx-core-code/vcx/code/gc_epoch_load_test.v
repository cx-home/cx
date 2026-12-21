module code

import os

// gc_epoch_load_test.v — cx-home/v#107 L3 (the loaded table becomes
// permanent), the clock site (the graded read's second arm, design-v107h
// 08:03 ET 12-04): under CX_GC_EPOCH_LOAD=2 the process's first clock read
// [$time:monotonic-now] — the pivots' t0, the end of their bulk load — takes
// a second vgc_set_permanent epoch and runs the promotion cycle there, before
// the read, so the timed statement's collections pre-mark the load instead of
// tracing it. Once per process: a later read takes nothing (each epoch makes
// what it promotes immortal; a second one would keep a dropped table).
// Under any other mode the read takes nothing; one process reads the switch
// once, so the other arms are the switch parse below; the loader site (unset
// or CX_GC_EPOCH_LOAD=1, the default since P24) is gc_epoch_load_table_test.v,
// its bound the reload loop below.

// gelr_out prints a result line and, when CX_GEL_OUT names a file, appends it
// there (a passing v test's output is hidden; the steps log quotes the file)
fn gelr_out(line string) {
	println(line)
	path := os.getenv('CX_GEL_OUT')
	if path != '' {
		mut f := os.open_append(path) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn test_the_first_clock_read_takes_the_load_epoch_once_under_the_switch() {
	os.setenv('CX_GC_EPOCH_LOAD', '2', true)
	caps_set_list(['clock']) or { panic(err) }
	assert gc_epoch_load_taken() == 0
	r := time_clock_stdlib_builtin('time-monotonic-now', []) or { panic('no answer') }
	assert r.str() != ''
	assert gc_epoch_load_taken() == 1, 'the first clock read took no epoch'
	_ = time_clock_stdlib_builtin('time-monotonic-now', []) or { panic('no answer') }
	assert gc_epoch_load_taken() == 1, 'a second clock read took another epoch'
}

// P24 epoch-default (cx-core-code#309 slice E): the loader site is the
// default — unset reads 1; '0' is the off arm; '2' the clock site; a value the
// switch does not know reads off (an explicit setting keeps today's path).
fn test_the_switch_reads_the_loader_site_unless_it_is_0_or_2() {
	assert gc_epoch_load_mode_of('') == 1
	assert gc_epoch_load_mode_of('1') == 1
	assert gc_epoch_load_mode_of('0') == 0
	assert gc_epoch_load_mode_of('2') == 2
	assert gc_epoch_load_mode_of('yes') == 0
	mut st := unsafe { gc_epoch_load_state() }
	was := st.mode
	os.unsetenv('CX_GC_EPOCH_LOAD')
	st.mode = -1
	assert gc_epoch_load_mode() == 1, 'unset did not read the loader site'
	os.setenv('CX_GC_EPOCH_LOAD', '0', true)
	st.mode = -1
	assert gc_epoch_load_mode() == 0, "'0' did not read off"
	st.mode = was
}

// gelr_csv writes the reload loop's CSV from a child awk, as
// gc_epoch_load_table_test.v's gelt_csv does (the test's heap holds none of
// its text)
fn gelr_csv(path string, rows int) {
	awk := "BEGIN { print \"a,b,c,d,s\"; for (i = 0; i < ${rows}; i++) printf \"%d,%d,%d,%d.5,k%d\\n\", i, (i * 7919) % 1000000, (i * 31) % 977, i % 100, (i * 13) % 500 }"
	r := os.execute('awk ${os.quoted_path(awk)} > ${os.quoted_path(path)}')
	assert r.exit_code == 0, r.output
}

// gelr_table is one load of the CSV at `p` into a table
fn gelr_table(p string) string {
	return "[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$t [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], d: [cast \$r.d :float], s: \$r.s}]]]\n  [\$count \$t]]"
}

const gelr_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/prof' as=prof]\n"

// THE BOUND (design-core309o, re-plan 8 addenda 6 + 7; NOTE 20:39 ET 12-04):
// through this site the permanent generation never passes a quarter of
// physical memory. An epoch promotes EVERYTHING live at that moment, not the
// load alone, so the budget is charged with the heap at the epoch (an
// over-estimate of the permanent set after it: the safe side): a load that
// would pass the epoch cap (8) or whose return finds the heap above the budget
// is not promoted — it stays ordinary heap, collected when dropped.
// (1) a program holding ballast of twice the budget live: a 64 MB+ load takes
// NO epoch — gc_epoch_load_ballast_test.v;
// (2) a program that loads the same big CSV again and again into one binding
// (the previous table dropped each turn), the budget 3.5 x one table's live
// bytes: at most 3 epochs, at most 4.5 x one table live after a full. Without
// the bound every load took an epoch and every dropped table stayed to exit
// (12 epochs, some 12 tables live after a full).
fn test_a_reload_loop_keeps_at_most_the_budget_of_tables_permanent() {
	dir := os.join_path(os.temp_dir(), 'cx-gc-epoch-reload-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 't.csv')
	caps_set_all()
	effects_trace_disable()
	gelr_csv(p, 4500000)
	mut st := unsafe { gc_epoch_load_state() }
	// one table's live bytes, the site off: what a full marks with the table
	// held, less what it marks without it
	st.mode = 0
	_ = eval_code('', gelr_libs + '[\$prof:gc-trigger]', 'cx') or { 'ERR ${err.msg()}' }
	_, m0, _ := vgc_last_full_probe()
	o0 := eval_code('', gelr_libs +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$t [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], d: [cast \$r.d :float], s: \$r.s}]]]\n      [= \$g [\$prof:gc-trigger]]\n  [\$count \$t]]", 'cx') or {
		'ERR ${err.msg()}'
	}
	_, m1, _ := vgc_last_full_probe()
	assert o0.contains('4500000'), o0.limit(200)
	one := if m1 > m0 { m1 - m0 } else { u64(0) }
	assert one >= 64 * 1024 * 1024, 'one table is ${one / 1024} KB live (under the 64 MB floor)'
	gc_collect()
	// (2) twelve loads under the loader site, the budget 3.5 x one table's live bytes
	// ((1), the ballast case, is gc_epoch_load_ballast_test.v: its own process,
	// as the conservative scan may keep a dropped ballast reachable)
	st.mode = 1
	st.taken = 0
	st.refused = 0
	st.promoted = 0
	st.budget = 3 * one + one / 2
	prog := gelr_libs +
		'[?let [= \$n [?for [in \$i [\$range 1 12]] [yield ${gelr_table(p)}]]]\n      [= \$g1 [\$prof:gc-trigger]]\n      [= \$g2 [\$prof:gc-trigger]]\n  [\$sum \$n]]'
	out := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	_, marked, perm := vgc_last_full_probe()
	taken := gc_epoch_load_taken()
	gelr_out('GELR out=${out.limit(40)} one_kb=${one / 1024} taken=${taken} refused=${st.refused} marked_kb=${marked / 1024} perm_kb=${perm / 1024} promoted_kb=${st.promoted / 1024} budget_kb=${st.budget / 1024}')
	assert out.contains('54000000'), out.limit(200)
	assert taken >= 1, 'the loader site took no epoch'
	assert taken <= 3, 'the reload loop took ${taken} epochs (budget three loads)'
	assert marked * 2 <= 9 * one, 'heap live after the full ${marked / 1024} KB > 4.5 x one table (${one / 1024} KB)'
}
