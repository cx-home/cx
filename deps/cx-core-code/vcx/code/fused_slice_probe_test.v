module code

import os

// fused_slice_probe_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] that
// probes a lookup map by a text slice of a field,
//
//   [?to-array [?for [in $c $customer] [where [$present [$map:get $codes [$str:slice $c.c_phone 1 2]]]] [yield $c]]]
//
// (TPC-H q22's candidates as the colbars kit writes it) is a selection's probe (fused_probe.v): the
// slice is the walker's (str_slice_text: 1-based, both ends inclusive, by code point, clamped), read
// once per dictionary entry or per row, and the kept records answer the walker's bytes. Before the
// fix the probe's key had to be a field, and under CX_STRICT_FALLBACK=1 q22 refused at 36:27.

fn fsp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_probe_by_a_text_slice_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-slice-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 20001}
	sb << 'ck,phone,bal,cc'
	mut x := u64(272275)
	for i in 0 .. 20000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// phone: 'CC-ddd-…' with CC 10..34; every 17th a short or non-ASCII text
		phone := if i % 17 == 0 { if i % 2 == 0 { '1' } else { 'é3-x' } } else { '${r[0] % 25 + 10}-${r[1] % 1000}-${r[2] % 10000}' }
		cc := ['AA', 'BB', 'CC', 'DD'][r[2] % 4]
		sb << '${i + 1},${phone},${f64(r[1] % 2000000) / 100.0 - 999.99:.2f},${cc}'
	}
	p := os.join_path(dir, 'customer.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$customer [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], c_phone: \$r.phone, c_acctbal: [cast \$r.bal :float], cc: \$r.cc}]]]\n      [= \$codes {'13': true, '31': true, '23': true, '29': true, '30': true, '18': true, '17': true, 'é3': true, '1': true}]\n"
	cases := {
		// q22's candidates as the kit writes them
		'q22-cand':   '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 2]]]] [yield \$c]]]'
		// its not, beside a float [where]; a slice of a dictionary column; bounds past the text
		'not-float':  '[?to-array [?for [in \$c \$customer] [where [> \$c.c_acctbal 0.00e0]] [where [not [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 2]]]]] [yield \$c]]]'
		'dict':       '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.cc 2 9]]]] [yield \$c]]]'
		'map-of':     '[?for-map [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 4 5]]]] [yield-map \$c.c_custkey true]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		b0 := g_fused_runs
		fsp_eval(head + '  [?to-array [?for [in \$c \$customer] [where [> \$c.c_acctbal 0.00e0]] [yield \$c]]]]', false)
		base := g_fused_runs - b0
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fsp_eval(prog, true)
			before := g_fused_runs
			fused := fsp_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
			assert g_fused_runs - before == base, '${name} on ${workers}: the comprehension walked'
		}
	}
	// a slice by a bound that is no literal, a slice of an int field: the walker's, the same answer
	for name, q in {
		'bound-field': '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 \$c.c_custkey]]]] [yield \$c]]]'
	} {
		prog := head + '  ' + q + ']'
		assert fsp_eval(prog, true) == fsp_eval(prog, false), '${name}: the answers differ'
	}
}
