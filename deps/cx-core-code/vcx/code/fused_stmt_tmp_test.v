module code

import os

// fused_stmt_tmp_test.v — cx-core-code#309 piece P19 (stmt-scratch-tmp; TPC-H q21 and q20, cx
// build --native): with the [?let]-bound maps' groups in the statement scratch, q21's timed
// statement still allocated 30.5 MB on the collected heap at SF1 and q20's 27.2 MB, against ~43 MB
// of room (cell pc309-p19c probe, box-2): $final's presence table and kept rows (a [?for-map]),
// the admitted maps' bit tables, the kept-row grouping's per-range arrays and q20's comparison
// operands. They now come from the statement's arena (fused_stmt_tmp.v), unmapped when the form
// ends.
//
// The checks, q21's and q20's shapes over synthetic lists in a def called by a top-level form
// (the form owns the statement's scratch): the program collects the heap after its load
// ([$prof:gc-trigger]) and reads the collector's counts ([$prof:mem-snapshot]) around the
// statement.
//   on:  q21's statement's heap bytes, scaled to SF1's lines, stay <= 20 MB (30.5 MB with the
//        switch off at SF1); q20's are fewer than with the switch off (27.2 MB at SF1, 14.3
//        on); the arena answered arrays and the form's end unmapped them;
//        with the pacer's room pinned at three quarters of the switch-off bytes, 0 collections
//        start inside the statement;
//   off: (g_st_off, CX_STMT_SCRATCH_TMP=0) no array is the arena's;
// every answer equals the walker's and the switch-off run's. A map that leaves its let, a lane its
// comprehension answers and a second statement after the first one's arena is unmapped each read
// as the heap's run does.

#include <sys/resource.h>
#include <sys/mman.h>

struct C.rusage {
	ru_minflt i64
}

fn C.getrusage(who int, usage &C.rusage) int
fn C.mincore(addr voidptr, len usize, vec &u8) int

// fst_minflt answers the process's minor page faults so far (every thread)
fn fst_minflt() i64 {
	mut ru := C.rusage{}
	C.getrusage(0, &ru)
	return ru.ru_minflt
}

// fst_cold_pages answers how many pages of the kept blocks are not resident (all) and how many of
// them lie in the bytes the first statement carved (carved: the faults a statement of the same
// shape takes in them; the untouched tail of a block was never resident and is not B2's to keep —
// design-core309m 17:25 ET 12-04)
fn fst_cold_pages() (int, int) {
	mut cold := 0
	mut cold_carved := 0
	$if macos {
		page := 16384
		for i, m in g_st_free {
			mut vec := []u8{len: int(m.bytes) / page}
			C.mincore(m.base, m.bytes, vec.data)
			used := if i < g_st_free_used.len { int(g_st_free_used[i]) } else { int(m.bytes) }
			upages := (used + page - 1) / page
			for j, v in vec {
				if v & 1 == 0 {
					cold++
					if j < upages {
						cold_carved++
					}
				}
			}
		}
	}
	return cold, cold_carved
}

fn fst_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// `n` lines: `ok` in order (a new order after 1 .. 7 lines), `sk` 0 .. 999, `rd` / `cd` 0 .. 29,
// `pk` 0 .. 49,999, `qt` 1.0 .. 50.0; the orders `ok` (every one) with `st` 0 / 1; the part
// suppliers `pk` x `sk` with `av` 0 .. 9,999.
fn fst_csv(dir string, n int) (string, string, string) {
	mut li := []string{cap: n + 1}
	li << 'ok,sk,rd,cd,pk,qt,rt,ct'
	mut x := u64(309019)
	mut key := i64(1)
	mut left := 1
	for _ in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		if left == 0 {
			key++
			left = int((r >> 3) % 7) + 1
		}
		left--
		rd := (r >> 11) % 30
		cd := (r >> 17) % 30
		li << '${key},${(r >> 5) % 1000},${rd},${cd},${(r >> 7) % 50000},${f64((r >> 13) % 50) + 1.0},1995-0${
			1 + rd / 10}-${10 + rd % 10},1995-0${1 + cd / 10}-${10 + cd % 10}'
	}
	mut od := []string{cap: int(key) + 1}
	od << 'ok,st,os'
	for k in 1 .. key + 1 {
		x = x * 6364136223846793005 + 1442695040888963407
		od << '${k},${(x >> 40) % 2},${['O', 'F'][(x >> 40) % 2]}'
	}
	mut su := []string{cap: 1001}
	su << 'sk,nm,nk'
	for i in 0 .. 1000 {
		su << '${i},Supplier#${100000 + i},${i % 25}'
	}
	mut ps := []string{cap: 200001}
	ps << 'pk,sk,av'
	for i in 0 .. 200000 {
		x = x * 6364136223846793005 + 1442695040888963407
		ps << '${i % 50000},${(i * 7 + int((x >> 20) % 5)) % 1000},${(x >> 33) % 10000}'
	}
	pl := os.join_path(dir, 'li.csv')
	po := os.join_path(dir, 'od.csv')
	pp := os.join_path(dir, 'ps.csv')
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	os.write_file(po, od.join('\n') + '\n') or { panic(err) }
	os.write_file(pp, ps.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'su.csv'), su.join('\n') + '\n') or { panic(err) }
	return pl, po, pp
}

const fst_libs = "[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/prof' as=prof]\n"

const fst_load = '  [?let [= \$r0 [\$csv:rows [\$io:open \$pl "r"]]]\n' +
	'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int], pk: [cast \$r.pk :int], qt: [cast \$r.qt :float], rt: \$r.rt, ct: \$r.ct}]]]\n' +
	'      [= \$r1 [\$csv:rows [\$io:open \$po "r"]]]\n' +
	'      [= \$od [?for [in \$r \$r1] [yield {ok: [cast \$r.ok :int], st: [cast \$r.st :int], os: \$r.os}]]]\n' +
	'      [= \$r3 [\$csv:rows [\$io:open [\$str:replace \$pp "ps.csv" "su.csv"] "r"]]]\n' +
	'      [= \$su [?for [in \$r \$r3] [yield {sk: [cast \$r.sk :int], nm: \$r.nm, nk: [cast \$r.nk :int]}]]]\n' +
	'      [= \$r2 [\$csv:rows [\$io:open \$pp "r"]]]\n' +
	'      [= \$ps [?for [in \$r \$r2] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], av: [cast \$r.av :int]}]]]\n' +
	'      [= \$n0 [\$count \$li]]\n' + '      [= \$g0 [\$prof:gc-trigger]]\n' +
	'      [= \$s0 [\$prof:mem-snapshot]]\n'

const fst_tail = '      [= \$s1 [\$prof:mem-snapshot]]\n' +
	'    [?str "G{[- \$s1@gc-collections-total \$s0@gc-collections-total]} B{[- \$s1@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} N{\$n0} A{\$ans}"]]]\n'

// q21's shape (SF1's kernels): a supplier map by name, a presence map of the finished orders,
// two maps of the lines' groups, the answer's [where]s read them by [$map:get] alone
const fst_q21_body =
	'      [= \$sasup [?for-map [in \$s \$su] [where [= \$s.nk 20]] [yield-map \$s.sk \$s.nm]]]\n' +
	'      [= \$final [?for-map [in \$o \$od] [where [= \$o.os "F"]] [yield-map \$o.ok true]]]\n' +
	'      [= \$supps [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + '      [= \$lates [?to-map [?for [in \$l \$li] [where [> \$l.rt \$l.ct]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + '      [= \$ans [?to-array [?for [in \$l \$li] [where [> \$l.rt \$l.ct]] [where [\$present [\$map:get \$sasup \$l.sk]]] [where [\$present [\$map:get \$final \$l.ok]]] [where [> [\$map:get \$supps \$l.ok] 1]] [where [= [\$map:get \$lates \$l.ok] 1]] [group-by [\$map:get \$sasup \$l.sk]] [order-by \$count desc \$key] [limit 100] [yield {s: \$key, n: \$count}]]]]\n'

// q20's shape (SF1's ratios: 1 % of the parts, a part supplier for 7.5 lines): a map by a pair of the
// lines' float sums, the part suppliers' [where] compares a
// column with a product of a pair lookup
const fst_q20_body =
	'      [= \$sh [?to-map [?for [in \$l \$li] [where [< \$l.pk 500]] [where [< \$l.rd 6]] [= \$q \$l.qt] [group-by (\$l.pk, \$l.sk)] [yield (\$key, [\$sum \$group/q])]]]]\n' + '      [= \$h [?to-map [?for [in \$x \$ps] [where [\$present [\$map:get \$sh (\$x.pk, \$x.sk)]]] [where [> \$x.av [* 0.5e0 [\$map:get \$sh (\$x.pk, \$x.sk)]]]] [group-by \$x.sk] [yield (\$key, true)]]]]\n' + '      [= \$ans [\$count [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$h \$x.sk]]] [yield \$x.sk]]]]]\n'

fn fst_prog(body string, pl string, po string, pp string, calls int) string {
	// a snapshot after each binding: the statement's bytes by binding ('P' in the answer)
	lines := body.split('\n').filter(it.len > 0)
	mut b := ''
	mut parts := []string{}
	for i, ln in lines {
		b += ln + '\n' + '      [= \$p${i} [\$prof:mem-snapshot]]\n'
		prev := if i == 0 { '\$s0' } else { '\$p${i - 1}' }
		parts << '{[- \$p${i}@gc-bytes-allocated-total ${prev}@gc-bytes-allocated-total]}'
	}
	tail := fst_tail.replace('A{\$ans}', 'P${parts.join(',')} A{\$ans}')
	mut s := fst_libs + '[?def run impure (\$pl \$po \$pp)\n' + fst_load + b + tail
	for _ in 0 .. calls {
		s += "[\$run '${pl}' '${po}' '${pp}']\n"
	}
	return s
}

// the last form's 'G<collections> B<bytes> N<rows>' and its answer
fn fst_last(out string) (i64, i64, i64, string) {
	g := out.last_index('G') or { return -1, -1, -1, '' }
	t := out[g..]
	return t[1..].i64(), t.all_after(' B').i64(), t.all_after(' N').i64(), t.all_after(' A')
}

// the last form's bytes by binding
fn fst_parts(out string) string {
	return out.all_after_last(' P').all_before(' A')
}

const fst_sf1_lines = i64(6001215)

fn fst_check(name string, body string, pl string, po string, pp string, sf1_bar bool) {
	want := fst_eval(fst_prog(body, pl, po, pp, 1), true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), '${name} walker: ${want.limit(300)}'
	_, _, _, wans := fst_last(want)
	prog := fst_prog(body, pl, po, pp, 3)
	g_fused_workers = 8
	// at SF1 a map's group arrays (1.5 million groups) are past fa_scratch's least and the
	// statement scratch's (fused_stmt_scratch.v); at this list's size they are under it
	g_fa_scratch_min = 64 * 1024
	defer {
		g_fa_scratch_min = 0
	}
	// the switch off: the heap's temporaries
	g_st_off = true
	a0 := g_st_arrays
	off := fst_eval(prog, false)
	g_st_off = false
	assert !off.starts_with('ERR') && !off.contains('CXER'), '${name} off: ${off.limit(300)}'
	_, obytes, rows, oans := fst_last(off)
	assert oans == wans, '${name} off: answer ${oans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_arrays == a0, '${name} off: ${g_st_arrays - a0} arrays came from the arena'
	// the room the load's collection leaves: three quarters of the switch-off statement's bytes
	room := int(obytes * 3 / 4 / (1024 * 1024))
	assert room >= 2, '${name}: the statement allocated ${obytes} bytes'
	gc_pin_headroom_mb(room)
	defer {
		gc_pin_headroom_mb(0)
	}
	a1 := g_st_arrays
	b1 := g_st_bytes
	k1 := g_st_blocks
	on := fst_eval(prog, false)
	assert !on.starts_with('ERR') && !on.contains('CXER'), '${name} on: ${on.limit(300)}'
	gc, bytes, _, ans := fst_last(on)
	sf1 := bytes * fst_sf1_lines / rows
	osf1 := obytes * fst_sf1_lines / rows
	println('fused_stmt_tmp: ${name} statement heap bytes on ${bytes} off ${obytes} (${rows} lines; at SF1 ${sf1 / 1000} KB on, ${osf1 / 1000} KB off); collections on ${gc} (room ${room} MB); arena arrays ${g_st_arrays - a1} bytes ${g_st_bytes - b1} blocks ${g_st_blocks - k1}; by binding on [${fst_parts(on)}] off [${fst_parts(off)}]')
	assert ans == wans, '${name} on: answer ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_arrays > a1, '${name} on: no array came from the statement\'s arena'
	assert g_st_live == 0 && g_st_maps.len == 0, '${name} on: ${g_st_live} arena bytes held after the last form'
	assert bytes < obytes, '${name} on: the statement allocated ${bytes} heap bytes, off ${obytes}'
	// the bar at SF1 is q21's (its lines are the statement's rows); q20's pass is over the part
	// suppliers, whose bytes a row this list does not reproduce (SF1's q20 reads 14.3 MB on, 27.2
	// off: the graded read's number)
	assert !sf1_bar || sf1 <= 20 * 1000 * 1000, '${name} on: the statement allocated ${bytes} heap bytes over ${rows} lines — ${sf1} at SF1, over 20 MB (off ${osf1})'
	assert gc == 0, '${name} on: ${gc} collections inside the statement with the room at ${room} MB (heap bytes ${bytes}, off ${obytes})'
}

fn test_q21_and_q20_statements_take_their_temporaries_from_the_arena() {
	$if !macos {
		println("fused_stmt_tmp: the arena is macOS's (mmap blocks); skipped")
		return
	}
	if st_env_off || ss_env_off {
		println('fused_stmt_tmp: CX_STMT_SCRATCH_TMP=0 / CX_STMT_SCRATCH=0 in the environment; skipped')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-tmp-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_st_off = false
	}
	caps_set_all()
	effects_trace_disable()
	pl, po, pp := fst_csv(dir, 1500000)
	fst_check('q21', fst_q21_body, pl, po, pp, true)
	fst_check('q20', fst_q20_body, pl, po, pp, false)
}

// each form the rule refuses or a value that leaves the statement: the heap's, the answers equal
// with the switch off and the walker's, read again by a later form after the arena is unmapped
fn test_what_leaves_the_statement_stays_on_the_heap() {
	$if !macos {
		return
	}
	if st_env_off || ss_env_off {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-tmp-esc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_st_off = false
	}
	caps_set_all()
	effects_trace_disable()
	pl, po, pp := fst_csv(dir, 400000)
	escapes := {
		// a [?for-map] its let answers
		'for-map':
			'[?def keep impure (\$pl \$po \$pp)\n' + fst_load + '      [= \$m [?for-map [in \$o \$od] [where [= \$o.st 1]] [yield-map \$o.ok true]]]\n' + '      [= \$c [\$count [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.ok]]] [yield \$l.ok]]]]]\n' + '    \$m]]\n'
		// a [?to-map] of groups its let answers (its bit table)
		'to-map':
			'[?def keep impure (\$pl \$po \$pp)\n' + fst_load + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + '      [= \$c [\$count [?to-array [?for [in \$l \$li] [where [> [\$map:get \$m \$l.ok] 1]] [yield \$l.ok]]]]]\n' + '    \$m]]\n'
		// a float lane the comprehension answers beside the comparison that reads it
		'lane':
			'[?def keep impure (\$pl \$po \$pp)\n' + fst_load + '      [= \$m [?to-array [?for [in \$l \$li] [= \$d [* 0.5e0 \$l.qt]] [where [> \$l.rd \$d]] [yield \$d]]]]\n' + '    \$m]]\n'
		// a map read another way than [$map:get] (its keys)
		'keys-read':
			'[?def keep impure (\$pl \$po \$pp)\n' + fst_load + '      [= \$m [?for-map [in \$o \$od] [where [= \$o.st 1]] [yield-map \$o.ok true]]]\n' + '      [= \$c [\$count [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.ok]]] [yield \$l.ok]]]]]\n' + '    [\$count [\$map:keys \$m]]]]\n'
	}
	for name, def in escapes {
		mut prog := fst_libs + def
		prog += "[?def take impure () [\$keep '${pl}' '${po}' '${pp}']]\n"
		// the value is made by one form and read by the next ones, after its form's arena is gone
		prog += '[\$count [\$take]]\n[?let [= \$v [\$take]] [\$count \$v]]\n[\$count [\$take]]\n'
		want := fst_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name} walker: ${want.limit(300)}'
		for w in [4, 16] {
			g_fused_workers = w
			g_st_off = true
			off := fst_eval(prog, false)
			g_st_off = false
			on := fst_eval(prog, false)
			assert off == want, '${name} workers ${w} off: ${off.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert on == want, '${name} workers ${w} on: ${on.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_st_live == 0, '${name} workers ${w}: ${g_st_live} arena bytes held after the last form'
		}
		println('fused_stmt_tmp: ${name}: the answers are the walker\'s, switch on and off')
	}
}

// a second statement builds its own maps and arena after the first one's is unmapped
fn test_a_second_statement_rebuilds_after_the_first_one_s_arena_is_freed() {
	$if !macos {
		return
	}
	if st_env_off || ss_env_off {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-tmp-two-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	pl, po, pp := fst_csv(dir, 400000)
	g_fused_workers = 8
	want := fst_eval(fst_prog(fst_q21_body, pl, po, pp, 1), true)
	_, _, _, wans := fst_last(want)
	// CX_STMT_SCRATCH_KEEP=0's run: each statement maps its own blocks and unmaps them at its end
	g_st_keep_off = true
	st_drop_kept()
	k0 := g_st_blocks
	r0 := g_ss_released
	two := fst_eval(fst_prog(fst_q21_body, pl, po, pp, 2), false)
	g_st_keep_off = false
	_, _, _, ans := fst_last(two)
	assert ans == wans, 'second statement: ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_blocks >= k0 + 2, 'two statements mapped ${g_st_blocks - k0} arena blocks (want one each at least)'
	assert g_ss_released >= r0 + 2, 'the forms released ${g_ss_released - r0} times'
	assert g_st_live == 0, '${g_st_live} arena bytes held after the last form'
	assert g_st_free.len == 0, 'switch off: ${g_st_free.len} blocks kept'
	println('fused_stmt_tmp: two statements, ${g_st_blocks - k0} arena blocks, the second answer the walker\'s')
	if st_keep_off {
		// CX_STMT_SCRATCH_KEEP=0: no block is kept — the part above is that run's test
		return
	}
	// slice B2: the first statement's blocks stay resident and zeroed (g_st_free); a second
	// statement of the same shape maps no new block — it takes the kept ones
	one := fst_eval(fst_prog(fst_q21_body, pl, po, pp, 1), false)
	_, _, _, ans1 := fst_last(one)
	assert ans1 == wans, 'first statement (keep on): ${ans1.limit(200)} differs from the walker\'s'
	k1 := g_st_blocks
	t1 := g_st_kept
	nfree := g_st_free.len
	cold_all, cold := fst_cold_pages()
	f0 := fst_minflt()
	again := fst_eval(fst_prog(fst_q21_body, pl, po, pp, 1), false)
	_, _, _, ans2 := fst_last(again)
	assert ans2 == wans, 'second statement (keep on): ${ans2.limit(200)} differs from the walker\'s'
	assert nfree > 0, 'the first statement kept no block'
	assert g_st_blocks == k1, 'the second statement of the same shape mapped ${g_st_blocks - k1} new arena blocks (want 0; ${nfree} kept)'
	assert g_st_kept > t1, 'the second statement took no kept block'
	assert cold < 16, 'the kept blocks held ${cold} pages not resident in the bytes the first statement carved, before the second statement (want under 16 faults; ${cold_all} in the whole blocks)'
	assert g_st_live == 0, '${g_st_live} arena bytes held after the last form'
	println('fused_stmt_tmp: keep: ${nfree} blocks kept, ${cold} of their carved pages not resident (${cold_all} in the whole blocks); the second statement mapped ${g_st_blocks - k1}, took ${g_st_kept - t1} kept (process minor faults over its whole eval ${fst_minflt() - f0})')
	st_drop_kept()
}

// slice B2's reserve: the first load of a table of 1,000,000 rows or more in the process maps 24 MB
// of blocks and makes every page resident, so the statement after it maps no block of its own up
// to 24 MB; a process that loads no such table maps nothing
fn test_a_big_load_leaves_the_arena_resident_and_a_small_one_maps_nothing() {
	$if !macos {
		return
	}
	if st_env_off || ss_env_off || st_keep_off {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-tmp-reserve-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		st_drop_kept()
	}
	caps_set_all()
	effects_trace_disable()
	g_fused_workers = 8
	// (c) a load under 1,000,000 rows: no reserve
	sl, so, sp := fst_csv(dir, 400000)
	g_st_reserved = false
	st_drop_kept()
	r0 := g_st_reserve_blocks
	small := fst_eval(fst_prog(fst_q21_body, sl, so, sp, 1), false)
	assert !small.starts_with('ERR'), small.limit(300)
	assert !g_st_reserved && g_st_reserve_blocks == r0, 'a 400,000-row load mapped ${g_st_reserve_blocks - r0} reserve blocks (want none)'
	// (b) a 1,100,000-row load: the reserve, and the statement after it maps no block
	bl, bo, bp := fst_csv(dir, 1100000)
	// q20's shape (the row B2 is for: SF1's q20 carves 16.8 MB) — under the 24 MB reserve; q21's
	// shape carves 30.7 MB here, over it (design-core309m 17:25 ET 12-04)
	want := fst_eval(fst_prog(fst_q20_body, bl, bo, bp, 1), true)
	_, _, _, wans := fst_last(want)
	g_st_reserved = false
	st_drop_kept()
	k0 := g_st_blocks
	r1 := g_st_reserve_blocks
	t0 := g_st_kept
	b0 := g_st_bytes
	got := fst_eval(fst_prog(fst_q20_body, bl, bo, bp, 1), false)
	_, _, _, ans := fst_last(got)
	assert ans == wans, 'after the reserve: ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_reserved && g_st_reserve_blocks == r1 + 3, 'a 1,100,000-row load mapped ${g_st_reserve_blocks - r1} reserve blocks (want 3: 24 MB)'
	assert g_st_bytes - b0 <= st_reserve_bytes, 'the statement carved ${g_st_bytes - b0} bytes, over the 24 MB reserve: the test\'s statement must fit it'
	assert g_st_bytes > b0 && g_st_kept > t0, 'the statement carved ${g_st_bytes - b0} arena bytes, ${g_st_kept - t0} from the reserve'
	assert g_st_blocks == k0, 'the statement after the load mapped ${g_st_blocks - k0} blocks of its own (want 0 up to 24 MB; it carved ${g_st_bytes - b0} bytes)'
	println('fused_stmt_tmp: reserve: ${g_st_reserve_blocks - r1} blocks at the load, the statement carved ${g_st_bytes - b0} bytes from ${g_st_kept - t0} of them, mapped ${g_st_blocks - k0}')
}
