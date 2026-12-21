module code

import os

// fused_sel_agg_scratch_test.v — cx-core-code#309 piece P22 (sel-agg-scratch, design-core309l's
// slice F; TPC-H q11, cx build --native): the q11 gate's route (fa_sel_agg, fused_sel_agg.v)
// takes its temporaries of 1 MB or more from the statement's arena (fused_stmt_tmp.v), not the
// collected heap. q11's statement allocated about 30 MB on a heap of 17–23 MB live — two
// collections inside it in 15 of 15 runs (2.75 ms; 1.78 with none, bar 2.61; box-p-dc309kt) — and
// the statement scratch (CX_STMT_SCRATCH=0) changed nothing on it.
//
// The checks, q11's shape at SF1's sizes and ratios (800,000 part suppliers of 200,000 parts and
// 10,000 suppliers in 25 nations; the selection keeps the 4 % whose supplier is German, about one
// row a part) in a def called by a top-level form (the form owns the statement's arena): the
// program collects the heap after its load ([$prof:gc-trigger]) and reads the collector's counts
// ([$prof:mem-snapshot]) around the statement.
//   on:  the gate's route answers the grouping; the statement's heap bytes are <= 6 MB; the arena
//        answered arrays and the form's end unmapped them;
//   off: (g_fa_sel_scr_off, CX_SEL_AGG_SCRATCH=0) the gate's route takes none of the arena's
//        arrays — today's bytes;
// every answer equals the walker's and the switch-off run's; the grouping's list, returned by its
// form and read by the next one after the arena is unmapped, reads as the heap's run does.

fn fsas_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// SF1's q11 tables: partsupp's 4 suppliers a part, supplier sk's nation sk % 25, so a part's 4
// suppliers lie in 4 different nations and 4 parts in 25 have one German (nation 7) supplier
fn fsas_csv(dir string) string {
	mut ps := []string{cap: 800001}
	ps << 'ps_partkey,ps_suppkey,ps_availqty,ps_supplycost'
	mut x := u64(309022)
	for p in 1 .. 200001 {
		for i in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			sk := (p + i * 2501) % 10000 + 1
			ps << '${p},${sk},${(x >> 20) % 9999 + 1},${f64((x >> 33) % 99901 + 100) / 100.0}'
		}
	}
	mut su := []string{cap: 10001}
	su << 's_suppkey,s_nationkey'
	for s in 1 .. 10001 {
		su << '${s},${(s - 1) % 25}'
	}
	mut na := []string{cap: 26}
	na << 'n_nationkey,n_name'
	for k in 0 .. 25 {
		na << '${k},${if k == 6 { 'GERMANY' } else { 'NATION${k}' }}'
	}
	os.write_file(os.join_path(dir, 'partsupp.csv'), ps.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'supplier.csv'), su.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'nation.csv'), na.join('\n') + '\n') or { panic(err) }
	return dir
}

const fsas_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/prof' as=prof]\n"

const fsas_load = '  [?let [= \$psr [\$csv:rows [\$io:open [?str "{\$dir}/partsupp.csv"] "r"]]]\n' +
	'      [= \$partsupp [?for [in \$r \$psr] [yield {ps_partkey: [cast \$r.ps_partkey :int], ps_suppkey: [cast \$r.ps_suppkey :int], ps_availqty: [cast \$r.ps_availqty :int], ps_supplycost: [cast \$r.ps_supplycost :float]}]]]\n' +
	'      [= \$sr [\$csv:rows [\$io:open [?str "{\$dir}/supplier.csv"] "r"]]]\n' +
	'      [= \$supplier [?for [in \$r \$sr] [yield {s_suppkey: [cast \$r.s_suppkey :int], s_nationkey: [cast \$r.s_nationkey :int]}]]]\n' +
	'      [= \$nr [\$csv:rows [\$io:open [?str "{\$dir}/nation.csv"] "r"]]]\n' +
	'      [= \$nation [?for [in \$r \$nr] [yield {n_nationkey: [cast \$r.n_nationkey :int], n_name: \$r.n_name}]]]\n' +
	'      [= \$g0 [\$prof:gc-trigger]]\n' + '      [= \$s0 [\$prof:mem-snapshot]]\n'

// q11's statement (bench/pivots/tpch/q11.cx), a snapshot after each binding
const fsas_body = [
	'      [= \$de [?for-map [in \$n \$nation] [where [= \$n.n_name "GERMANY"]] [yield-map \$n.n_nationkey true]]]',
	'      [= \$desup [?for-map [in \$s \$supplier] [where [\$present [\$map:get \$de \$s.s_nationkey]]] [yield-map \$s.s_suppkey true]]]',
	'      [= \$stock [?to-array [?for [in \$x \$partsupp] [where [\$present [\$map:get \$desup \$x.ps_suppkey]]] [= \$v [* \$x.ps_supplycost \$x.ps_availqty]] [group-by \$x.ps_partkey] [yield {ps_partkey: \$key, value: [\$sum \$group/v]}]]]]',
	'      [= \$floor [* [\$sum [?for [in \$s \$stock] [yield \$s.value]]] 0.0001000000e0]]',
	'      [= \$ans [?to-array [?for [in \$s \$stock] [where [> \$s.value \$floor]] [order-by \$s.value desc] [yield \$s]]]]',
]

fn fsas_prog(dir string, calls int) string {
	mut b := ''
	mut parts := []string{}
	for i, ln in fsas_body {
		b += ln + '\n' + '      [= \$p${i} [\$prof:mem-snapshot]]\n'
		prev := if i == 0 { '\$s0' } else { '\$p${i - 1}' }
		parts << '{[- \$p${i}@gc-bytes-allocated-total ${prev}@gc-bytes-allocated-total]}'
	}
	last := '\$p${fsas_body.len - 1}'
	tail := '    [?str "G{[- ${last}@gc-collections-total \$s0@gc-collections-total]} B{[- ${last}@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} P${parts.join(',')} A{[\$count \$ans]}:{[?reduce \$ans [using [?fn (\$a \$r) [+ \$a [* \$r.value [cast \$r.ps_partkey :float]]]]] [init 0.0e0]]}:{[\$nth \$ans 1]}"]]]\n'
	mut s := fsas_libs + '[?def run impure (\$dir)\n' + fsas_load + b + tail
	for _ in 0 .. calls {
		s += "[\$run '${dir}']\n"
	}
	return s
}

// the last form's collections, heap bytes, bytes by binding and answer
fn fsas_last(out string) (i64, i64, string, string) {
	g := out.last_index('G') or { return -1, -1, '', '' }
	t := out[g..]
	return t[1..].i64(), t.all_after(' B').i64(), t.all_after(' P').all_before(' A'), t.all_after(' A')
}

// 6 MB (design-core309m 18:40 ET 12-04): the graded read box-p-dc309mt read q11 2.22 ms (bar 2.64) at 5.6 MB a statement;
// the answer's 1.2 MB and the remainder stay on the heap.
// 6.5 MB (RULING design-core309q 22:29 ET 12-04): on the landing base 68d6f3443 (V d8bf0a2576) the statement reads
// 6,138,577 on / 20,785,769 off, against 5,622,194 / 20,269,386 on a29b3c83f's old base: the +516,359 sits in
// binding 3 of BOTH arms (the base's bytes, not the slice's). The slice itself is the carve, off minus on:
// 14,647,192 bytes on both bases to the byte — fsas_carve guards that; the absolute bar alone reads the base.
const fsas_bar = i64(6500) * 1000
const fsas_carve = i64(14) * 1000 * 1000

fn test_q11_statement_takes_the_gate_s_temporaries_from_the_arena() {
	$if !macos {
		println("fused_sel_agg_scratch: the arena is macOS's (mmap blocks); skipped")
		return
	}
	if st_env_off || ss_env_off || fa_sel_agg_env_off {
		println('fused_sel_agg_scratch: CX_STMT_SCRATCH_TMP=0 / CX_STMT_SCRATCH=0 / CX_FUSED_SEL_AGG=0 in the environment; skipped')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-sel-agg-scr-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_sel_scr_off = false
	}
	caps_set_all()
	effects_trace_disable()
	fsas_csv(dir)
	want := fsas_eval(fsas_prog(dir, 1), true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), 'walker: ${want.limit(300)}'
	_, _, _, wans := fsas_last(want)
	prog := fsas_prog(dir, 3)
	g_fused_workers = 8
	// the switch off: the gate's temporaries on the heap, as before
	g_fa_sel_scr_off = true
	s0 := g_fa_sel_agg
	a0 := g_fa_sel_scr_arrays
	off := fsas_eval(prog, false)
	g_fa_sel_scr_off = false
	assert !off.starts_with('ERR') && !off.contains('CXER'), 'off: ${off.limit(300)}'
	ogc, obytes, oparts, oans := fsas_last(off)
	assert g_fa_sel_agg > s0, 'off: the gate\'s route (fa_sel_agg) did not answer q11\'s grouping'
	assert oans == wans, 'off: answer ${oans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_fa_sel_scr_arrays == a0, 'off: ${g_fa_sel_scr_arrays - a0} of the gate\'s arrays came from the arena'
	s1 := g_fa_sel_agg
	a1 := g_fa_sel_scr_arrays
	b1 := g_st_bytes
	on := fsas_eval(prog, false)
	assert !on.starts_with('ERR') && !on.contains('CXER'), 'on: ${on.limit(300)}'
	gc, bytes, parts, ans := fsas_last(on)
	println('fused_sel_agg_scratch: q11 statement heap bytes on ${bytes} off ${obytes} (bar ${fsas_bar}); collections on ${gc} off ${ogc}; the gate\'s arena arrays ${g_fa_sel_scr_arrays - a1}, arena bytes ${g_st_bytes - b1}; by binding on [${parts}] off [${oparts}]')
	assert g_fa_sel_agg > s1, 'on: the gate\'s route (fa_sel_agg) did not answer q11\'s grouping'
	assert ans == wans, 'on: answer ${ans.limit(200)} differs from the walker\'s ${wans.limit(200)}'
	assert g_fa_sel_scr_arrays > a1, 'on: none of the gate\'s arrays came from the statement\'s arena'
	assert g_st_live == 0 && g_st_maps.len == 0, 'on: ${g_st_live} arena bytes held after the last form'
	assert bytes <= fsas_bar, 'on: q11\'s statement allocated ${bytes} heap bytes, over ${fsas_bar} (off ${obytes}; by binding [${parts}])'
	assert obytes - bytes >= fsas_carve, 'on: the arena took ${obytes - bytes} of q11\'s heap bytes (off ${obytes}, on ${bytes}), under ${fsas_carve}'
}

// the gate's grouping returned by its form and read by later forms after the arena is unmapped:
// the walker's answer, switch on and off
fn test_the_gate_s_list_leaves_its_statement_on_the_heap() {
	$if !macos {
		return
	}
	if st_env_off || ss_env_off || fa_sel_agg_env_off {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-sel-agg-scr-esc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_sel_scr_off = false
	}
	caps_set_all()
	effects_trace_disable()
	fsas_csv(dir)
	mut prog := fsas_libs + '[?def keep impure (\$dir)\n' + fsas_load + fsas_body[0] + '\n' +
		fsas_body[1] + '\n' + fsas_body[2] + '\n    \$stock]]\n'
	prog += "[?def take impure () [\$keep '${dir}']]\n"
	prog += '[?let [= \$v [\$take]] [?str "{[\$count \$v]}:{[?reduce \$v [using [?fn (\$a \$r) [+ \$a [* \$r.value [cast \$r.ps_partkey :float]]]]] [init 0.0e0]]}:{[\$nth \$v 1]}"]]\n'
	prog += '[?let [= \$w [\$take]] [= \$m [?to-array [?for [in \$r \$w] [where [> \$r.value 100000.0e0]] [yield \$r.ps_partkey]]]] [\$count \$m]]\n'
	want := fsas_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), 'walker: ${want.limit(300)}'
	for w in [4, 16] {
		g_fused_workers = w
		g_fa_sel_scr_off = true
		off := fsas_eval(prog, false)
		g_fa_sel_scr_off = false
		a0 := g_fa_sel_scr_arrays
		on := fsas_eval(prog, false)
		assert off == want, 'workers ${w} off: ${off.limit(200)} differs from the walker\'s ${want.limit(200)}'
		assert on == want, 'workers ${w} on: ${on.limit(200)} differs from the walker\'s ${want.limit(200)}'
		assert g_fa_sel_scr_arrays > a0, 'workers ${w} on: none of the gate\'s arrays came from the arena'
		assert g_st_live == 0, 'workers ${w}: ${g_st_live} arena bytes held after the last form'
	}
	println('fused_sel_agg_scratch: the gate\'s list read after its form: the walker\'s answers, switch on and off')
}
