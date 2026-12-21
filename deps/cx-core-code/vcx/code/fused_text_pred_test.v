module code

import os

// fused_text_pred_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] that is a
// text test of a text field by a quoted string,
//
//   [?for-map [in $p $part] [where [$contains $p.p_name "green"]] [yield-map $p.p_partkey true]]      (q9)
//   [?for-map [in $p $part] [where [$str:starts-with $p.p_name "forest"]] [yield-map $p.p_partkey true]] (q20)
//   [?for-map [in $p $part] [where [= $p.p_size 15]] [where [$str:ends-with $p.p_type "BRASS"]] [yield-map $p.p_partkey $p]] (q2)
//
// is a selection's [where] (sf_where_preds): the lookup map (fused_map.v), the filtered pass-through
// (fused_select.v) and the grouped pass's [where]s (fused_list.v) read it on the columns — a
// dictionary's entries tested once each, a plain text column's cells per row — and answer the
// walker's bytes. Before the fix no kernel took one and the comprehension walked: under
// CX_STRICT_FALLBACK=1 q2, q9 and q20 refused at their part maps ('[?for generator filter]').
// A test by a field, a test of a non-text field and a rebound name stay the walker's.

fn ftp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'pk,name,ptype,size,note'
	colors := ['green', 'forest', 'almond', 'antique', 'blush', 'forest green', 'ivory', 'métallic', 'grün', 'navy']
	kinds := ['STANDARD BRASS', 'SMALL PLATED TIN', 'MEDIUM POLISHED BRASS', 'LARGE BRUSHED STEEL', 'ECONOMY ANODIZED COPPER', 'PROMO BURNISHED BRASS']
	mut x := u64(272273)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// name: three words drawn from colors (many distinct texts: a plain column), ptype: few (a dictionary)
		name := '${colors[r[0] % 10]} ${colors[r[1] % 10]} ${colors[(r[0] >> 8) % 10]}'
		note := if i % 13 == 0 { '' } else { 'n${r[2] % 100000}' }
		sb << '${i + 1},${name},${kinds[r[2] % 6]},${r[3] % 50 + 1},${note}'
	}
	return sb.join('\n') + '\n'
}

fn ftp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_text_test_where_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-text-pred-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'part.csv')
	os.write_file(p, ftp_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$part [?for [in \$r \$r0] [yield {p_partkey: [cast \$r.pk :int], p_name: \$r.name, p_type: \$r.ptype, p_size: [cast \$r.size :int], note: \$r.note}]]]\n"
	map_cases := {
		// q9's green parts, q20's forest parts, q2's brass parts of size 15 as the kit writes them
		'q9-contains':   '[?for-map [in \$p \$part] [where [\$contains \$p.p_name "green"]] [yield-map \$p.p_partkey true]]'
		'q20-starts':    '[?for-map [in \$p \$part] [where [\$str:starts-with \$p.p_name "forest"]] [yield-map \$p.p_partkey true]]'
		'q2-ends':       '[?for-map [in \$p \$part] [where [= \$p.p_size 15]] [where [\$str:ends-with \$p.p_type "BRASS"]] [yield-map \$p.p_partkey \$p]]'
		// q16's part filter: a not of a starts-with of a dictionary column beside an inequality
		'q16-not':       '[?for-map [in \$p \$part] [where [not [= \$p.p_type "SMALL PLATED TIN"]]] [where [not [\$str:starts-with \$p.p_type "MEDIUM POLISHED"]]] [yield-map \$p.p_partkey \$p.p_size]]'
		// a non-ASCII needle, an empty needle (every row), a needle no row holds, an and / or tree
		'utf8':          '[?for-map [in \$p \$part] [where [\$contains \$p.p_name "grün"]] [yield-map \$p.p_partkey \$p.p_name]]'
		'empty-needle':  '[?for-map [in \$p \$part] [where [\$str:ends-with \$p.p_name ""]] [yield-map \$p.p_partkey true]]'
		'none-kept':     '[?for-map [in \$p \$part] [where [\$contains \$p.p_name "zzz"]] [yield-map \$p.p_partkey true]]'
		'tree':          '[?for-map [in \$p \$part] [where [or [\$contains \$p.p_name "ivory"] [and [\$str:starts-with \$p.p_name "navy"] [not [\$str:ends-with \$p.p_name "navy"]]]]] [yield-map \$p.p_partkey true]]'
		// an empty cell in the tested column
		'empty-cells':   '[?for-map [in \$p \$part] [where [\$str:starts-with \$p.note "n1"]] [yield-map \$p.p_partkey true]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		// the fused passes the program runs besides the map: $part's rows, and a map with no [where]
		// (fused_map.v takes it on the parent) — a case's map that runs fused adds the same count
		bprog := head + '  [?for-map [in \$p \$part] [yield-map \$p.p_partkey true]]]'
		b0 := g_fused_runs
		ftp_eval(bprog, false)
		base := g_fused_runs - b0
		for name, q in map_cases {
			mprog := head + '  ' + q + ']'
			walk := ftp_eval(mprog, true)
			before := g_fused_runs
			fused := ftp_eval(mprog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
			assert g_fused_runs - before == base, '${name} on ${workers}: the map walked (${g_fused_runs - before} fused passes, ${base} with a fused map)'
		}
		// the filtered pass-through: the kept records, a shaped list
		sel := head + '  [?to-array [?for [in \$p \$part] [where [\$contains \$p.p_name "forest"]] [where [> \$p.p_size 10]] [yield \$p]]]]'
		swalk := ftp_eval(sel, true)
		sb := g_fused_select_runs
		sfused := ftp_eval(sel, false)
		assert swalk == sfused, 'selection on ${workers}: the answers differ'
		assert g_fused_select_runs > sb, 'selection on ${workers}: no fused pass ran'
	}
	// the walker's: a test by a field, a test of an int field, a rebound contains
	walker_cases := {
		'by-field':  '[?for-map [in \$p \$part] [where [\$contains \$p.p_name \$p.note]] [yield-map \$p.p_partkey true]]'
		'int-field': '[?for-map [in \$p \$part] [where [\$contains \$p.p_size "1"]] [yield-map \$p.p_partkey true]]'
	}
	for name, q in walker_cases {
		prog := head + '  ' + q + ']'
		assert ftp_eval(prog, true) == ftp_eval(prog, false), '${name}: the answers differ'
	}
}

// TPC-H q13's and q16's "A followed by B" test as the colbars kit writes it (SQL's LIKE '%A%B%'),
//
//   [?let [= $ps [$str:split-limit $o.o_comment "special" 1]] [and [= [$count $ps] 2] [$contains [$nth $ps 2] "requests"]]]
//
// is a text test of the one field too: the text holds A, and B after A's first occurrence
// (str-split-limit's one split at the first A; [''] for an empty text). q13 groups the orders it
// does not keep by customer; q16 maps the suppliers it keeps.
fn test_an_a_then_b_text_test_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-text-then-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 20001}
	sb << 'ok,ck,comment'
	words := ['special', 'requests', 'Customer', 'Complaints', 'pending', 'specialrequests', 'furious', '', 'requests special', 'Customer  Complaints']
	mut x := u64(272274)
	for i in 0 .. 20000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		cm := if i % 11 == 0 { '' } else { '${words[r[0] % 10]} x ${words[r[1] % 10]} y ${words[r[2] % 10]}'.trim_space() }
		sb << '${i + 1},${r[2] % 500 + 1},${cm}'
	}
	p := os.join_path(dir, 'orders.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$orders [?for [in \$r \$r0] [yield {o_orderkey: [cast \$r.ok :int], o_custkey: [cast \$r.ck :int], o_comment: \$r.comment}]]]\n"
	q13 := '[?to-map [?for [in \$o \$orders] [where [not [?let [= \$ps [\$str:split-limit \$o.o_comment "special" 1]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "requests"]]]]] [group-by \$o.o_custkey] [yield (\$key, \$count)]]]'
	q16 := '[?for-map [in \$s \$orders] [where [?let [= \$ps [\$str:split-limit \$s.o_comment "Customer" 1]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "Complaints"]]]] [yield-map \$s.o_orderkey true]]'
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in {
			'q13': q13
			'q16': q16
		} {
			prog := head + '  ' + q + ']'
			walk := ftp_eval(prog, true)
			// the program's other fused pass ($orders' rows) runs on the walker side too: count both sides
			b0 := g_fused_runs
			ftp_eval(head + '  [?for-map [in \$s \$orders] [yield-map \$s.o_orderkey true]]]', false)
			base := g_fused_runs - b0
			before := g_fused_runs
			fused := ftp_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
			assert g_fused_runs - before == base, '${name} on ${workers}: the comprehension walked'
		}
	}
	// another limit, a needle by a field, a third [and] term: the walker's, the same answer
	for name, q in {
		'limit-2':  '[?for-map [in \$s \$orders] [where [?let [= \$ps [\$str:split-limit \$s.o_comment "Customer" 2]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "Complaints"]]]] [yield-map \$s.o_orderkey true]]'
		'count-3':  '[?for-map [in \$s \$orders] [where [?let [= \$ps [\$str:split-limit \$s.o_comment "x" 1]] [and [= [\$count \$ps] 3] [\$contains [\$nth \$ps 2] "y"]]]] [yield-map \$s.o_orderkey true]]'
	} {
		prog := head + '  ' + q + ']'
		assert ftp_eval(prog, true) == ftp_eval(prog, false), '${name}: the answers differ'
	}
}
