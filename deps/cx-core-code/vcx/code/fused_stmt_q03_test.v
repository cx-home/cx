module code

import os

// fused_stmt_q03_test.v — cx-core-code#309 piece P23 (q03-scratch, slice G; TPC-H q03 and q15, cx
// build --native): with the loader-site epoch on, q03's timed statement starts a collection inside
// it in 13 of 15 runs of the graded read (6.91 ms, 6.33 with none) and q15's in 15 of 15 (3.17
// ms, 2.68 with none). q03's $ans pass allocated 14.9 MB at SF1 and q15's $rev binding 19.2 MB
// (box-2 probe, slice B on); their big arrays now come from the statement's arena
// (fused_stmt_tmp.v), unmapped when the form ends.
//
// The check, each shape over synthetic lists at SF1's ratios in a def called by a top-level form
// (the form owns the statement's scratch): the program collects the heap after its load
// ([$prof:gc-trigger]) and reads the collector's counts ([$prof:mem-snapshot]) around each
// binding.
//   on:  the pass's heap bytes (q03's $ans, q15's $rev), scaled to SF1's lines, stay under
//        the shape's bar (fsq_q03_bar, fsq_q15_bar); the arena answered arrays and the form's end unmapped them; with the pacer's
//        room pinned at three quarters of the arena-off bytes, 0 collections start inside the
//        statement;
//   off: (g_st_off, CX_STMT_SCRATCH_TMP=0) no array is the arena's;
// every answer equals the walker's and the arena-off run's.

const fsq_sf1_lines = i64(6001215)

// fsq_q03_bar / fsq_q15_bar: the pass's heap bytes at SF1's lines with the arena on — set at the
// graded build's reading (design-core309n 19:47, confirmed by design-core309o 19:50): 751de5ca3 read
// q03's $ans 7.58 MB and q15's $rev 9.76 MB here (real SF1: 7.11 / 8.98 MB against 14.88 / 19.18
// with CX_STMT_SCRATCH_PASS=0). What is left is outside slice G's core sites: the gathered list's
// columns (cx-core-data colbuf_alloc in gather_field_by / column_of_floats; q15 5.7 MB at SF1) and
// q03's grown group arrays and fa_post_eval's answers. The test is the regression guard; the slice
// is judged by the graded numbers.
// fsq_q03_bar 9 MB (RULING design-core309q 22:29 ET 12-04): on the landing base 68d6f3443 (V d8bf0a2576) q03 pass 2
// reads 8,568,079 at SF1 on (2,141,829 at 1,500,170 lines; off 4,647,384), against 7,577 KB on (1,894,291; off 4,512,891)
// on b0f2be9f2's old base — the off arm grew too, and the base's group rooms (fa_open_room) leave the arena 27 arrays
// in place of 33. The run-5 product read of this branch on this base holds (q03 on/off 0.921). fsq_q15_bar unchanged.
const fsq_q03_bar = i64(9 * 1000 * 1000)
const fsq_q15_bar = i64(10 * 1000 * 1000)

// day `d` (0 = 1992-01-01) as 'YYYY-MM-DD'
fn fsq_date(d int) string {
	z := d + 8035 + 719468 // days since 1970-01-01, shifted to 0000-03-01
	era := z / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	y := yoe + era * 400 + (if m <= 2 { 1 } else { 0 })
	return '${y:04}-${m:02}-${day:02}'
}

// SF1's ratios (suppliers: one for 15 customers, a line's at random): a customer for 10 orders, 1 .. 7 lines an order (4 on average); a customer's
// segment one of 5; an order's date 1992-01-01 .. 1998-08-02; a line ships 1 .. 121 days after it.
fn fsq_csv(dir string, orders int) (string, string, string, string) {
	custs := orders / 10
	mut cu := []string{cap: custs + 1}
	cu << 'ck,seg'
	segs := ['AUTOMOBILE', 'BUILDING', 'FURNITURE', 'HOUSEHOLD', 'MACHINERY']
	mut x := u64(309023)
	for c in 1 .. custs + 1 {
		x = x * 6364136223846793005 + 1442695040888963407
		cu << '${c},${segs[(x >> 33) % 5]}'
	}
	mut od := []string{cap: orders + 1}
	od << 'ok,ck,od,sp'
	mut li := []string{cap: orders * 4 + 1}
	li << 'ok,ep,dc,sd,sk'
	supps := if custs / 15 > 0 { custs / 15 } else { 1 }
	for k in 1 .. orders + 1 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 20
		d := int((r >> 3) % 2406)
		od << '${k},${(r >> 15) % u64(custs) + 1},${fsq_date(d)},0'
		for _ in 0 .. int(r % 7) + 1 {
			x = x * 6364136223846793005 + 1442695040888963407
			s := x >> 24
			li << '${k},${f64(s % 9000000) / 100.0 + 900.0},${f64((s >> 25) % 11) / 100.0},${fsq_date(
				d + int((s >> 30) % 121) + 1)},${(s >> 37) % u64(supps) + 1}'
		}
	}
	mut su := []string{cap: supps + 1}
	su << 'sk,nm,ad,ph'
	for k in 1 .. supps + 1 {
		su << '${k},Supplier#${k:09},addr ${k * 7919 % 100003},${10 + k % 25}-${k % 900 + 100}'
	}
	ps := os.join_path(dir, 'su.csv')
	os.write_file(ps, su.join('\n') + '\n') or { panic(err) }
	pc := os.join_path(dir, 'cu.csv')
	po := os.join_path(dir, 'od.csv')
	pl := os.join_path(dir, 'li.csv')
	os.write_file(pc, cu.join('\n') + '\n') or { panic(err) }
	os.write_file(po, od.join('\n') + '\n') or { panic(err) }
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	return pc, po, pl, ps
}

const fsq_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/prof' as=prof]\n"

// the lists' load: customers, orders and lines (q03), lines and suppliers (q15)
const fsq_load = '  [?let [= \$r0 [\$csv:rows [\$io:open \$pc "r"]]]\n' +
	'      [= \$customer [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], c_mktsegment: \$r.seg}]]]\n' +
	'      [= \$r1 [\$csv:rows [\$io:open \$po "r"]]]\n' +
	'      [= \$orders [?for [in \$r \$r1] [yield {o_orderkey: [cast \$r.ok :int], o_custkey: [cast \$r.ck :int], o_orderdate: \$r.od, o_shippriority: [cast \$r.sp :int]}]]]\n' +
	'      [= \$r2 [\$csv:rows [\$io:open \$pl "r"]]]\n' +
	'      [= \$li [?for [in \$r \$r2] [yield {l_orderkey: [cast \$r.ok :int], l_suppkey: [cast \$r.sk :int], l_extendedprice: [cast \$r.ep :float], l_discount: [cast \$r.dc :float], l_shipdate: \$r.sd}]]]\n' +
	'      [= \$r3 [\$csv:rows [\$io:open \$ps "r"]]]\n' +
	'      [= \$supplier [?for [in \$r \$r3] [yield {s_suppkey: [cast \$r.sk :int], s_name: \$r.nm, s_address: \$r.ad, s_phone: \$r.ph}]]]\n' +
	'      [= \$n0 [\$count \$li]]\n' + '      [= \$g0 [\$prof:gc-trigger]]\n' +
	'      [= \$s0 [\$prof:mem-snapshot]]\n'

// q03's statement as bench/tpch/q03.cx has it; the pass the bar reads is $ans (binding 2)
const fsq_q03 = [
	'      [= \$building [?for-map [in \$c \$customer] [where [= \$c.c_mktsegment "BUILDING"]] [yield-map \$c.c_custkey true]]]',
	'      [= \$open [?for-map [in \$o \$orders] [where [< \$o.o_orderdate "1995-03-15"]] [where [\$present [\$map:get \$building \$o.o_custkey]]] [yield-map \$o.o_orderkey \$o]]]',
	'      [= \$ans [?to-array [?for [in \$l \$li] [where [> \$l.l_shipdate "1995-03-15"]] [where [\$present [\$map:get \$open \$l.l_orderkey]]] [= \$rev [* \$l.l_extendedprice [- 1 \$l.l_discount]]] [group-by \$l.l_orderkey] [= \$o [\$map:get \$open \$key]] [= \$revenue [\$sum \$group/rev]] [order-by \$revenue desc \$o.o_orderdate] [limit 10] [yield {l_orderkey: \$key, revenue: \$revenue, o_orderdate: \$o.o_orderdate, o_shippriority: \$o.o_shippriority}]]]]',
]

// q15's statement as bench/tpch/q15.cx has it; the pass the bar reads is $rev (binding 0)
const fsq_q15 = [
	'      [= \$rev [?to-map [?for [in \$l \$li] [where [>= \$l.l_shipdate "1996-01-01"]] [where [< \$l.l_shipdate "1996-04-01"]] [= \$v [* \$l.l_extendedprice [- 1 \$l.l_discount]]] [group-by \$l.l_suppkey] [yield (\$key, [\$sum \$group/v])]]]]',
	'      [= \$top [\$max [\$map:values \$rev]]]',
	'      [= \$ans [?to-array [?for [in \$s \$supplier] [where [\$present [\$map:get \$rev \$s.s_suppkey]]] [where [= [\$map:get \$rev \$s.s_suppkey] \$top]] [order-by \$s.s_suppkey] [yield {s_suppkey: \$s.s_suppkey, s_name: \$s.s_name, s_address: \$s.s_address, s_phone: \$s.s_phone, total_revenue: [\$map:get \$rev \$s.s_suppkey]}]]]]',
]

fn fsq_prog(body []string, f []string, calls int) string {
	mut b := ''
	mut parts := []string{}
	for i, ln in body {
		b += ln + '\n' + '      [= \$p${i} [\$prof:mem-snapshot]]\n'
		prev := if i == 0 { '\$s0' } else { '\$p${i - 1}' }
		parts << '{[- \$p${i}@gc-bytes-allocated-total ${prev}@gc-bytes-allocated-total]}'
	}
	last := '\$p${body.len - 1}'
	tail := '    [?str "G{[- ${last}@gc-collections-total \$s0@gc-collections-total]} B{[- ${last}@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} N{\$n0} P${parts.join(',')} A{\$ans}"]]]\n'
	mut s := fsq_libs + '[?def run impure (\$pc \$po \$pl \$ps)\n' + fsq_load + b + tail
	for _ in 0 .. calls {
		s += "[\$run '${f[0]}' '${f[1]}' '${f[2]}' '${f[3]}']\n"
	}
	return s
}

fn fsq_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// the last form's 'G<collections> B<bytes> N<rows>', its bytes by binding and its answer
fn fsq_last(out string) (i64, i64, i64, []i64, string) {
	g := out.last_index('G') or { return -1, -1, -1, []i64{}, '' }
	t := out[g..]
	parts := t.all_after(' P').all_before(' A').split(',').map(it.i64())
	return t[1..].i64(), t.all_after(' B').i64(), t.all_after(' N').i64(), parts, t.all_after(' A')
}

// fsq_check runs shape `name` (bar on binding `bi`): the walker's answer, the arena off, the arena
// on (room pinned), and answers the on-arm pass bytes at SF1's lines
fn fsq_check(name string, body []string, bi int, bar i64, f []string) []string {
	want := fsq_eval(fsq_prog(body, f, 1), true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), '${name} walker: ${want.limit(300)}'
	_, _, _, _, wans := fsq_last(want)
	assert wans.len > 20, '${name} walker answer: ${want.limit(300)}'
	prog := fsq_prog(body, f, 3)
	g_fused_workers = 8
	// at SF1 the passes' arrays are past fa_scratch's least; at these lists' size under it
	g_fa_scratch_min = 64 * 1024
	g_st_off = true
	a0 := g_st_arrays
	off := fsq_eval(prog, false)
	g_st_off = false
	assert !off.starts_with('ERR') && !off.contains('CXER'), '${name} off: ${off.limit(300)}'
	_, obytes, rows, oparts, oans := fsq_last(off)
	assert oans == wans, '${name} off: answer ${oans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_arrays == a0, '${name} off: ${g_st_arrays - a0} arrays came from the arena'
	room := int(obytes * 3 / 4 / (1024 * 1024))
	assert room >= 2, '${name}: the statement allocated ${obytes} bytes'
	gc_pin_headroom_mb(room)
	defer {
		gc_pin_headroom_mb(0)
	}
	a1 := g_st_arrays
	b1 := g_st_bytes
	on := fsq_eval(prog, false)
	assert !on.starts_with('ERR') && !on.contains('CXER'), '${name} on: ${on.limit(300)}'
	gc, bytes, _, parts, ans := fsq_last(on)
	assert parts.len == body.len && oparts.len == body.len, '${name}: bytes by binding ${parts} / ${oparts}'
	sf1 := parts[bi] * fsq_sf1_lines / rows
	osf1 := oparts[bi] * fsq_sf1_lines / rows
	println('fused_stmt_q03: ${name} pass ${bi} heap bytes on ${parts[bi]} off ${oparts[bi]} (${rows} lines; at SF1 ${sf1 / 1000} KB on, ${osf1 / 1000} KB off); statement on ${bytes} off ${obytes}; collections on ${gc} (room ${room} MB); arena arrays ${g_st_arrays - a1} bytes ${g_st_bytes - b1}; by binding on ${parts} off ${oparts}')
	assert ans == wans, '${name} on: answer ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_st_arrays > a1, '${name} on: no array came from the statement\'s arena'
	assert g_st_live == 0 && g_st_maps.len == 0, '${name} on: ${g_st_live} arena bytes held after the last form'
	// the bar and the collections: read for both shapes before the test fails
	mut bad := []string{}
	if sf1 > bar {
		bad << '${name} on: pass ${bi} allocated ${parts[bi]} heap bytes over ${rows} lines — ${sf1} at SF1, over ${bar} (off ${osf1}; by binding on ${parts} off ${oparts})'
	}
	if gc != 0 {
		bad << '${name} on: ${gc} collections inside the statement with the room at ${room} MB (heap bytes ${bytes}, off ${obytes})'
	}
	return bad
}

fn test_q03_and_q15_passes_take_their_big_arrays_from_the_arena() {
	$if !macos {
		println("fused_stmt_q03: the arena is macOS's (mmap blocks); skipped")
		return
	}
	if st_env_off || ss_env_off {
		println('fused_stmt_q03: CX_STMT_SCRATCH_TMP=0 / CX_STMT_SCRATCH=0 in the environment; skipped')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-stmt-q03-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_st_off = false
		g_fa_scratch_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	pc, po, pl, ps := fsq_csv(dir, 375000)
	f := [pc, po, pl, ps]
	mut bad := fsq_check('q03', fsq_q03, 2, fsq_q03_bar, f)
	bad << fsq_check('q15', fsq_q15, 0, fsq_q15_bar, f)
	assert bad.len == 0, bad.join('; ')
}
