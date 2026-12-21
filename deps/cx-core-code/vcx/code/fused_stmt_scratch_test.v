module code

import os

// fused_stmt_scratch_test.v — cx-core-code#309 piece P19 (stmt_scratch; TPC-H q21, cx build
// --native): q21's statement allocates 94.9 MB at SF1 against 43 MB of room before the heap's
// next collection, so every run pays a collection inside it (cell box-p-pc309p16t; with none it
// read 9.61 ms against 11.35, cell box-p-pc309p19s0). Most of those bytes are the groups of its
// two [?let]-bound maps ($supps, $lates), read by [$map:get] alone. The arrays of such a map now
// come from the statement's scratch (fused_stmt_scratch.v) and go back when the top-level form
// ends.
//
// The check, q21's shape over 1,000,000 rows in a def (the compiled tree's let: the binding's
// site, fcomp_eval_keep): the program collects the heap after its load ([$prof:gc-trigger]) and
// reads the collector's counts ([$prof:mem-snapshot]) before the first map and after the answer.
//   on:  the window's heap bytes stay under the room the load's collection left (the pacer
//        pinned at three quarters of the off run's window bytes: q21's 94.9 MB against 43) and
//        it runs 0 collections; the two maps' arrays are the scratch's
//        (g_ss_arrays, g_ss_bytes), the form's end releases them (g_ss_released), and the
//        window's heap bytes are the off run's less the arrays';
//   off: (g_ss_off, CX_STMT_SCRATCH=0) the window's bytes pass that room — a collection is
//        owed inside it — and no array is the scratch's;
// the answers are equal, and the walker's. A map that leaves its let (the let's body answers
// it) is the heap's: its form answers it whole, read after later forms ended.

fn fss_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// `n` rows: `ok` in order, a new key after 1 or 2 rows; `sk` 0 .. 39; `rd` / `cd` 0 .. 29;
// `b1` / `b2` eight-byte ints no query reads (the load's live bytes).
fn fss_csv(dir string, n int) string {
	mut sb := []string{cap: n + 1}
	sb << 'ok,sk,rd,cd,b1,b2'
	mut x := u64(309019)
	mut key := i64(1)
	mut left := 1
	for _ in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		if left == 0 {
			key += i64(r % 3) + 1
			left = int((r >> 3) % 2) + 1
		}
		left--
		sb << '${key},${(r >> 5) % 40},${(r >> 11) % 30},${(r >> 17) % 30},${key * 4000000007},${i64(r) * 1000003}'
	}
	p := os.join_path(dir, 'lt.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

const fss_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/prof' as=prof]\n"

const fss_load = '  [?let [= \$r0 [\$csv:rows [\$io:open \$p "r"]]]\n' +
	'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int], b1: [cast \$r.b1 :int], b2: [cast \$r.b2 :int]}]]]\n'

const fss_supps = '[?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'

const fss_lates = '[?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'

// q21's shape: two maps of the list's groups, read by the answer's [where]s alone
fn fss_q21(p string, calls int) string {
	mut s := fss_libs + '[?def run impure (\$p)\n' + fss_load + '      [= \$n0 [\$count \$li]]\n' +
		'      [= \$g0 [\$prof:gc-trigger]]\n' + '      [= \$s0 [\$prof:mem-snapshot]]\n' +
		'      [= \$supps ${fss_supps}]\n' + '      [= \$lates ${fss_lates}]\n' +
		'      [= \$ans [?to-array [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [where [> [\$map:get \$supps \$l.ok] 1]] [where [= [\$map:get \$lates \$l.ok] 1]] [group-by \$l.sk] [order-by \$count desc \$key] [limit 100] [yield {s: \$key, n: \$count}]]]]\n' +
		'      [= \$s1 [\$prof:mem-snapshot]]\n' +
		'    [?str "G{[- \$s1@gc-collections-total \$s0@gc-collections-total]} B{[- \$s1@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} H{\$s0@heap-bytes} N{\$n0} A{\$ans}"]]]\n'
	for _ in 0 .. calls {
		s += "[\$run '${p}']\n"
	}
	return s
}

// the map leaves its let: the let's body answers it
fn fss_escape(p string, calls int) string {
	mut s := fss_libs + '[?def keepm impure (\$p)\n' + fss_load + '      [= \$m ${fss_supps}]\n' +
		'      [= \$c [\$count [?to-array [?for [in \$l \$li] [where [> [\$map:get \$m \$l.ok] 1]] [yield \$l.ok]]]]]\n' +
		'    \$m]]\n'
	for _ in 0 .. calls {
		s += "[\$count [\$map:keys [\$keepm '${p}']]]\n"
	}
	s += "[\$keepm '${p}']\n"
	for _ in 0 .. 2 {
		s += "[\$count [\$map:keys [\$keepm '${p}']]]\n"
	}
	return s
}

// the last form's 'G<collections> B<bytes> H<live bytes>' and its answer
fn fss_last(out string) (i64, i64, i64, string) {
	g := out.last_index('G') or { return -1, -1, -1, '' }
	t := out[g..]
	return t[1..].i64(), t.all_after(' B').i64(), t.all_after(' H').i64(), t.all_after(' A')
}

fn test_a_let_bound_maps_arrays_come_from_the_statement_s_scratch() {
	$if !macos {
		println('fused_stmt_scratch: paged scratch is macOS\'s (fa_scratch); skipped')
		return
	}
	if ss_env_off {
		println('fused_stmt_scratch: CX_STMT_SCRATCH=0 in the environment; skipped')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-scratch-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_ss_off = false
		g_fa_scratch_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	// every array of the two maps is a paged one at this size (fa_scratch's least is 4 MB: q21's
	// 1.5 million groups are 6 MB an int array, these 667,000 are 2.7)
	g_fa_scratch_min = 64 * 1024
	n := 1000000
	p := fss_csv(dir, n)
	// the walker's answer, once (one call)
	want := fss_eval(fss_q21(p, 1), true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), 'walker: ${want.limit(300)}'
	_, _, _, wans := fss_last(want)
	assert wans.len > 100, 'walker: no answer in ${want.limit(300)}'
	prog := fss_q21(p, 4)
	// the room the load's collection leaves: three quarters of the window's heap bytes with the
	// arrays on the heap (the pacer pinned there, gc_pin_headroom_mb) — q21's 94.9 MB against 43
	g_ss_off = true
	g_fused_workers = 4
	probe := fss_eval(prog, false)
	g_ss_off = false
	_, pbytes, plive, _ := fss_last(probe)
	assert pbytes > 0 && plive > 0, 'probe: ${probe.limit(300)}'
	room := int(pbytes * 3 / 4 / (1024 * 1024))
	assert room >= 8, 'probe: the window allocated ${pbytes} bytes'
	gc_pin_headroom_mb(room)
	println('fused_stmt_scratch: window heap bytes ${pbytes} (live after the load ${plive}): the room pinned at ${room} MB')
	for w in [4, 16] {
		g_fused_workers = w
		// off: the heap's arrays, a collection inside the window
		g_ss_off = true
		a0 := g_ss_arrays
		off := fss_eval(prog, false)
		g_ss_off = false
		assert !off.starts_with('ERR') && !off.contains('CXER'), 'off ${w}: ${off.limit(300)}'
		ogc, obytes, _, oans := fss_last(off)
		assert oans == wans, 'off ${w}: answer ${oans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
		assert g_ss_arrays == a0, 'off ${w}: ${g_ss_arrays - a0} arrays came from the scratch'
		// on
		a1 := g_ss_arrays
		b1 := g_ss_bytes
		r1 := g_ss_released
		n1 := g_ss_binds
		two0 := g_fa_run_two
		on := fss_eval(prog, false)
		assert !on.starts_with('ERR') && !on.contains('CXER'), 'on ${w}: ${on.limit(300)}'
		gc, bytes, _, ans := fss_last(on)
		println('fused_stmt_scratch: workers ${w} window collections on ${gc} off ${ogc}, heap bytes on ${bytes} off ${obytes}; scratch arrays ${g_ss_arrays - a1} bytes ${g_ss_bytes - b1}, bindings admitted ${g_ss_binds - n1}, forms that released ${g_ss_released - r1}, run_two ${g_fa_run_two - two0}')
		assert ans == wans, 'on ${w}: answer ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
		// off, the window's bytes pass the room: a collection is owed inside it (it starts there;
		// whether it also ends there is the collector's pace over this process's heap)
		assert obytes > i64(room) * 1024 * 1024, 'off ${w}: the window allocated ${obytes} bytes, under the ${room} MB room — the check needs a larger window'
		assert bytes < i64(room) * 1024 * 1024, 'on ${w}: the window allocated ${bytes} heap bytes — over the ${room} MB room the load left (off ${obytes}): a collection is owed inside it'
		assert g_ss_binds > n1, 'on ${w}: no binding was admitted at a compiled site'
		assert g_ss_arrays - a1 >= 32, 'on ${w}: ${g_ss_arrays - a1} arrays came from the scratch (want 32: four calls, two maps, each its first rows, rows, keys and counts)'
		assert g_ss_released > r1, 'on ${w}: no top-level form released the scratch'
		assert g_ss_scr.maps.len == 0 && g_ss_live == 0, 'on ${w}: ${g_ss_scr.maps.len} mappings are held after the last form'
		assert gc == 0, 'on ${w}: the window ran ${gc} collections (want 0); heap bytes on ${bytes} off ${obytes}'
		assert bytes < obytes - 20 * i64(n) / 2, 'on ${w}: the window allocated ${bytes} heap bytes, off ${obytes}'
	}
}

fn test_a_map_that_leaves_its_let_stays_on_the_heap() {
	$if !macos {
		return
	}
	if ss_env_off {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-scratch-esc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fss_csv(dir, 400000)
	prog := fss_escape(p, 3)
	want := fss_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), 'walker: ${want.limit(300)}'
	for w in [4, 16] {
		g_fused_workers = w
		a0 := g_ss_arrays
		n0 := g_ss_binds
		got := fss_eval(prog, false)
		assert got == want, 'workers ${w}: the answer (${got.len} bytes) differs from the walker\'s (${want.len} bytes): ${got.limit(200)}'
		assert g_ss_arrays == a0 && g_ss_binds == n0, 'workers ${w}: a map its let answers was admitted (${g_ss_binds - n0} bindings, ${g_ss_arrays - a0} arrays)'
		println('fused_stmt_scratch: workers ${w} a map that leaves its let: ${got.len} bytes, the walker\'s; 0 arrays from the scratch')
	}
}
