module code

import os

// gc_epoch_load_table_test.v — cx-home/v#107 L3, the loader site (design-v107h
// 08:03 ET 12-04): under CX_GC_EPOCH_LOAD=1 a CSV load into a table (the
// columnar comprehension over csv:rows, fused or walked) that leaves 64 MB or
// more of the heap live takes a vgc_set_permanent epoch at its return and
// runs the promotion there, so the loaded table is pre-marked by every later
// full collection instead of traced. The program reads no clock. The number:
// the full collection after the load ([$prof:gc-trigger], the table live)
// traces at most 25 % of what it marks (marked minus the permanent bytes,
// vgc_last_full_probe, cx-home/v plev/epoch-again); before the loader site it
// traced all of it (the clock-read site never fired).

// gelt_csv writes the table's CSV from a child process (awk), so the test's
// heap holds none of its text: in a cx run the start-up epoch's snapshot sees
// a few hundred KB of start-up garbage, not the file's (stale allocation bits
// of unswept garbage make its slots candidates, and a load that reuses them
// under the start-up promotion — which lands inside the load — is promoted)
fn gelt_csv(path string, rows int) {
	awk := "BEGIN { print \"a,b,c,d,s\"; for (i = 0; i < ${rows}; i++) printf \"%d,%d,%d,%d.5,k%d\\n\", i, (i * 7919) % 1000000, (i * 31) % 977, i % 100, (i * 13) % 500 }"
	r := os.execute('awk ${os.quoted_path(awk)} > ${os.quoted_path(path)}')
	assert r.exit_code == 0, r.output
}

// gelt_out prints a result line and, when CX_GEL_OUT names a file, appends it
// there (a passing v test's output is hidden; the steps log quotes the file)
fn gelt_out(line string) {
	println(line)
	path := os.getenv('CX_GEL_OUT')
	if path != '' {
		mut f := os.open_append(path) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn test_a_large_table_load_becomes_permanent_with_no_clock_read() {
	dir := os.join_path(os.temp_dir(), 'cx-gc-epoch-load-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 't.csv')
	// P24 epoch-default (cx-core-code#309 slice E): NOTHING set — the loader
	// site is the default
	os.unsetenv('CX_GC_EPOCH_LOAD')
	caps_set_all()
	effects_trace_disable()
	// 4.5 M rows: some 89 MB live as columns (2.5 M rows were 48 MB, under the floor)
	gelt_csv(p, 4500000)
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/prof' as=prof]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$t [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], d: [cast \$r.d :float], s: \$r.s}]]]\n      [= \$g1 [\$prof:gc-trigger]]\n      [= \$g2 [\$prof:gc-trigger]]\n  [\$count \$t]]"
	out := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	_, marked, perm := vgc_last_full_probe()
	traced := if marked > perm { marked - perm } else { u64(0) }
	gelt_out('GELT out=${out.limit(40)} marked_kb=${marked / 1024} perm_kb=${perm / 1024} traced_kb=${traced / 1024}')
	assert out.contains('4500000'), out.limit(200)
	assert marked > 64 * 1024 * 1024, 'the table was not live at the full: marked ${marked / 1024} KB'
	assert traced * 4 <= marked, 'the full after the load traced ${traced / 1024} KB of ${marked / 1024} KB marked (perm ${perm / 1024} KB)'
}
