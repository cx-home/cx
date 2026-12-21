module code

import os

// gc_epoch_load_ballast_test.v — cx-core-code#309 P24 epoch-default, THE
// BOUND (design-core309o NOTE 20:39 ET 12-04): through the loader site the
// permanent generation never passes a quarter of physical memory. An epoch
// promotes EVERYTHING live at that moment, not the load alone, so the budget
// is charged with the heap at the epoch: a program holding ballast of twice
// the budget live when a 64 MB+ load returns takes NO epoch (refused 1,
// taken 0). Charged with the load's own bytes it took one and made the
// ballast permanent. Its own process: in gc_epoch_load_test.v's the dropped
// ballast stayed reachable to the conservative scan and fed the reload loop's
// heap.

// gelb_out prints a result line and, when CX_GEL_OUT names a file, appends it
// there (a passing v test's output is hidden; the steps log quotes the file)
fn gelb_out(line string) {
	println(line)
	path := os.getenv('CX_GEL_OUT')
	if path != '' {
		mut f := os.open_append(path) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn gelb_csv(path string, rows int) {
	awk := "BEGIN { print \"a,b,c,d,s\"; for (i = 0; i < ${rows}; i++) printf \"%d,%d,%d,%d.5,k%d\\n\", i, (i * 7919) % 1000000, (i * 31) % 977, i % 100, (i * 13) % 500 }"
	r := os.execute('awk ${os.quoted_path(awk)} > ${os.quoted_path(path)}')
	assert r.exit_code == 0, r.output
}

const gelb_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/prof' as=prof]\n"

fn test_a_load_with_ballast_over_the_budget_live_takes_no_epoch() {
	dir := os.join_path(os.temp_dir(), 'cx-gc-epoch-ballast-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 't.csv')
	caps_set_all()
	effects_trace_disable()
	gelb_csv(p, 4500000)
	table := "[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$t [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], d: [cast \$r.d :float], s: \$r.s}]]]\n  [\$count \$t]]"
	mut st := unsafe { gc_epoch_load_state() }
	// one table's live bytes, the site off
	st.mode = 0
	_ = eval_code('', gelb_libs + '[\$prof:gc-trigger]', 'cx') or { 'ERR ${err.msg()}' }
	_, m0, _ := vgc_last_full_probe()
	o0 := eval_code('', gelb_libs +
		table.replace('\n  [\$count', '\n      [= \$g [\$prof:gc-trigger]]\n  [\$count'), 'cx') or {
		'ERR ${err.msg()}'
	}
	_, m1, _ := vgc_last_full_probe()
	assert o0.contains('4500000'), o0.limit(200)
	one := if m1 > m0 { m1 - m0 } else { u64(0) }
	assert one >= 64 * 1024 * 1024, 'one table is ${one / 1024} KB live (under the 64 MB floor)'
	gc_collect()
	// the budget four tables' live bytes (one load alone fits it); ballast of
	// twice the budget held live through the load
	st.mode = 1
	st.taken = 0
	st.refused = 0
	st.promoted = 0
	st.budget = 4 * one
	ballast := []u8{len: int(2 * st.budget), init: 1}
	ob := eval_code('', gelb_libs + table, 'cx') or { 'ERR ${err.msg()}' }
	taken, refused := gc_epoch_load_taken(), st.refused
	gelb_out('GELB out=${ob.limit(40)} one_kb=${one / 1024} ballast_kb=${ballast.len / 1024} taken=${taken} refused=${refused} promoted_kb=${st.promoted / 1024} budget_kb=${st.budget / 1024}')
	assert ballast[ballast.len - 1] == 1
	assert ob.contains('4500000'), ob.limit(200)
	assert taken == 0 && refused == 1, 'with ballast of 2 x the budget live the load took ${taken} epochs (refused ${refused})'
}
