module code

import os

// fused_probe_miss_test.v — cx-core-code#309 piece 117 (probe_miss): a text probe's row whose key
// the map does not hold allocates nothing. A [where] that probes a lookup map of text keys by a
// plain text field, or by a slice of one,
//
//   [?to-array [?for [in $c $customer] [where [$present [$map:get $codes [$str:slice $c.c_phone 1 2]]]] [yield $c]]]
//
// (TPC-H q22's candidates: 150,000 customers, 7 of 25 country codes kept) reads the probe's table
// once a row (sp_has_text). Before the fix every row made the slice's text (a copy of its bytes)
// and every row the map does not hold made an error value — the table was read `m[k] or { false }`,
// and a missed read of that form builds the "map key does not exist" error before the or-block
// answers — so the pass's workers met at the allocator: box-p (arm64), kit rel-06bee9734, q22's
// query window sampled x30 (STREAMS-box-p/state/measure/sr273p/run-99150/q22.s2.sample.txt): 1,063
// of the pass's 1,088 samples under sp_has_text, 937 of them in the error value's allocation, and
// the caller waited on that pass for 102 of its 201 samples.
//
// Now the table is asked whether it holds the key before it is read, and a slice of a short ASCII
// text is looked up where its bytes are (sp_slice_peek); the answers are the walker's, as before.

fn fpm_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fpm_file(tag string, rows int, odd bool) (string, string) {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-miss-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	mut sb := []string{cap: rows + 1}
	sb << 'ck,phone,bal'
	mut x := u64(309115)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// phone: 'CC-ddd-dddd-i' with CC 10..34, every text its own; with `odd` every 17th a short
		// or a non-ASCII text
		phone := if odd && i % 17 == 0 {
			if i % 2 == 0 { '1' } else { 'é3-x${i}' }
		} else {
			'${r[0] % 25 + 10}-${r[1] % 1000}-${r[2] % 10000}-${i}'
		}
		sb << '${i + 1},${phone},${f64(r[1] % 2000000) / 100.0 - 999.99:.2f}'
	}
	p := os.join_path(dir, 'customer.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return dir, p
}

fn fpm_head(p string, codes string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$customer [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], c_phone: \$r.phone, c_acctbal: [cast \$r.bal :float]}]]]\n      [= \$codes ${codes}]\n"
}

// the bound: a probe that keeps no row costs no more than a text comparison that keeps no row —
// under eight bytes a row beyond it (before the fix: the slice's copy and the error value, some
// tens of bytes a row)
fn test_a_text_probe_that_misses_allocates_nothing_a_row() {
	rows := 40000
	dir, p := fpm_file('alloc', rows, false)
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	head := fpm_head(p, "{'zz': true, '99': true, '7': true}")
	base := head + '  [\$count [?to-array [?for [in \$c \$customer] [where [= \$c.c_phone "zz"]] [yield \$c.c_custkey]]]]]'
	for name, w in {
		'slice': '[\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 2]]]'
		'field': '[\$present [\$map:get \$codes \$c.c_phone]]'
	} {
		prog := head + '  [\$count [?to-array [?for [in \$c \$customer] [where ${w}] [yield \$c.c_custkey]]]]]'
		for workers in [0, 4] {
			g_fused_workers = workers
			fpm_eval(base, false) // warm: each program's own first-run costs
			fpm_eval(prog, false)
			r0 := g_fused_runs
			a0 := gc_total_allocated()
			b := fpm_eval(base, false)
			a1 := gc_total_allocated()
			r1 := g_fused_runs
			s := fpm_eval(prog, false)
			a2 := gc_total_allocated()
			assert b.trim_space() == '0', b
			assert s.trim_space() == '0', s
			assert g_fused_runs - r1 == r1 - r0, '${name} on ${workers}: the comprehension walked'
			cost := i64(a2 - a1) - i64(a1 - a0)
			println('${name} on ${workers}: ${rows} rows, none kept: ${cost} bytes beyond a text comparison (${f64(cost) / f64(rows):.2f} a row)')
			assert cost < i64(rows) * 8, '${name} on ${workers}: ${cost} bytes for ${rows} rows the map does not hold'
		}
	}
}

// the answers: hits, misses, a key whose value is null, short and non-ASCII texts, a slice past the
// text's end — the walker's bytes on one worker and on four
fn test_a_text_probe_answers_as_the_walker() {
	dir, p := fpm_file('same', 20000, true)
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	head := fpm_head(p, "{'13': true, '31': true, '23': null, '29': false, 'é3': true, '1': true, '': true}")
	cases := {
		'slice':     '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 2]]]] [yield \$c]]]'
		'not-slice': '[?to-array [?for [in \$c \$customer] [where [> \$c.c_acctbal 0.00e0]] [where [not [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 2]]]]] [yield \$c.c_custkey]]]'
		'past-end':  '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 40 44]]]] [yield \$c.c_custkey]]]'
		'one-byte':  '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes [\$str:slice \$c.c_phone 1 1]]]] [yield \$c.c_custkey]]]'
		'field':     '[?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes \$c.c_phone]]] [yield \$c.c_custkey]]]'
		'not-field': '[?to-array [?for [in \$c \$customer] [where [not [\$present [\$map:get \$codes \$c.c_phone]]]] [yield \$c.c_custkey]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		b0 := g_fused_runs
		fpm_eval(head + '  [?to-array [?for [in \$c \$customer] [where [> \$c.c_acctbal 0.00e0]] [yield \$c.c_custkey]]]]', false)
		base := g_fused_runs - b0
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fpm_eval(prog, true)
			before := g_fused_runs
			fused := fpm_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert g_fused_runs - before == base, '${name} on ${workers}: the comprehension walked'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
		}
	}
}

// the switch: with g_sp_miss_off the probe reads its table as before, and answers the same
fn test_a_text_probe_answers_the_same_read_as_before() {
	dir, p := fpm_file('switch', 20000, true)
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_miss_off = false
	}
	caps_set_all()
	effects_trace_disable()
	head := fpm_head(p, "{'13': true, '31': true, '23': null, '29': false, 'é3': true, '1': true}")
	for workers in [0, 4] {
		g_fused_workers = workers
		for q in ['[\$str:slice \$c.c_phone 1 2]', '\$c.c_phone'] {
			prog := head + '  [?to-array [?for [in \$c \$customer] [where [\$present [\$map:get \$codes ${q}]]] [yield \$c.c_custkey]]]]'
			g_sp_miss_off = true
			off := fpm_eval(prog, false)
			g_sp_miss_off = false
			on := fpm_eval(prog, false)
			assert !on.starts_with('ERR '), on
			assert on == off, '${q} on ${workers}: the answers differ'
		}
	}
}
