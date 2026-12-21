module code

import os

// fused_load_row_map_test.v — cx-core-code#298 (cx pivots unpivot verb, cx interpreted; report card
// match pivots-pivot-verb, row 'p2 unpivot, whole process time'): a CSV load that rebuilds each row's
// map entry by entry,
//
//   [?for [in $r $x] [yield [$map:merge [?for [in ($c, $s) [$map:entries $r]]
//                                         [yield [$map:entry $c [?if [= $c "id"] [then [cast $s :int]] [else [cast $s :float]]]]]]]]]
//
// is a column load too (fused_load_*.v): one field per header field, in header order, each read as
// the value the entry's expression picks for that header name.
//
// The card's program (box-p-rc07, 1e5 rows x 101 columns): 7,157 ms vs pandas 561 ms (12.8x); the
// verb itself 0.82 ms. The load built a single-entry map per cell and merged 101 of them per row
// (~1 us a cell, the merge ~80 %).
//
// The cases: the loaded list and an unpivot over it, answered as the walker answers, on one thread
// and on 4 and 7 byte ranges; a text value, a value through a reversed [= "id" $c], a nested
// [?if]; a cell the cast refuses leaves the load to the walker; other yields (another library's
// merge, a value that reads another binding, a filter on the entries) are not the shape.

fn frm_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn frm_csv(rows int, cols int) string {
	mut sb := []string{cap: rows + 1}
	mut h := ['id']
	for j in 1 .. cols + 1 {
		h << 'c${j:03}'
	}
	h << 'tag'
	sb << h.join(',')
	mut x := u64(298298)
	for i in 0 .. rows {
		mut r := [i.str()]
		for _ in 0 .. cols {
			x = x * 6364136223846793005 + 1442695040888963407
			r << '${f64((x >> 33) % 1000003) / 7.0:.6f}'
		}
		r << 't${i % 13}'
		sb << r.join(',')
	}
	return sb.join('\n') + '\n'
}

fn frm_prog(path string, value string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/table' as=table]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield [\$map:merge [?for [in (\$c, \$s) [\$map:entries \$r]] [yield [\$map:entry \$c ${value}]]]]]]]\n  ${q}]"
}

fn test_a_load_that_rebuilds_the_row_map_reads_into_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-load-rowmap-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	base := frm_csv(12000, 12)
	files := {
		'plain':   base
		'refuses': base.replace('\n2999,', '\n2999,x')
	}
	caps_set_all()
	effects_trace_disable()
	values := {
		'card':     '[?if [= \$c "id"] [then [cast \$s :int]] [else [?if [= \$c "tag"] [then \$s] [else [cast \$s :float]]]]]'
		'reversed': '[?if [= "tag" \$c] [then \$s] [else [?if [= "id" \$c] [then [cast \$s :int]] [else [cast \$s :float]]]]]'
		'text':     '\$s'
	}
	queries := {
		'list':    '\$d'
		'unpivot': '[\$table:unpivot [?for [in \$r \$d] [yield [\$map:remove \$r "tag"]]] {index: "id"}]'
	}
	for workers in [0, 4, 7] {
		g_fused_workers = workers
		for fname, body in files {
			path := os.join_path(dir, '${fname}.csv')
			os.write_file(path, body) or { panic(err) }
			for vname, v in values {
				for qname, q in queries {
					if vname == 'text' && qname == 'unpivot' {
						continue
					}
					prog := frm_prog(path, v, q)
					walk := frm_eval(prog, true)
					before := g_fused_load_runs
					fused := frm_eval(prog, false)
					ran := g_fused_load_runs > before
					refused := fname == 'refuses' && vname != 'text'
					assert walk == fused, '${fname} ${vname} ${qname} on ${workers} ranges: the load answers differently from the walker'
					assert ran == !refused, '${fname} ${vname} ${qname} on ${workers} ranges: the load pass ran: ${ran}'
					if !refused {
						assert !walk.starts_with('ERR '), '${fname} ${vname} ${qname}: ${walk}'
					}
				}
			}
		}
	}
	g_fused_workers = 0
	// not the shape: the walker answers
	path := os.join_path(dir, 'plain.csv')
	for y in ['[\$map:merge [?for [in (\$c, \$s) [\$map:entries \$r]] [yield [\$map:entry \$c [cast \$r.id :int]]]]]',
		'[\$map:merge [?for [in (\$c, \$s) [\$map:entries \$r]] [where [!= \$c "tag"]] [yield [\$map:entry \$c \$s]]]]',
		'[\$map:merge [?for [in (\$c, \$s) [\$map:entries \$r]] [yield [\$map:entry \$s \$c]]]]',
		'[\$m2:merge [?for [in (\$c, \$s) [\$map:entries \$r]] [yield [\$map:entry \$c \$s]]]]'] {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/set' as=m2]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n  [?for [in \$r \$x] [yield ${y}]]]"
		walk := frm_eval(prog, true)
		before := g_fused_load_runs
		fused := frm_eval(prog, false)
		assert walk == fused, '${y}: the answers differ'
		assert g_fused_load_runs == before, '${y}: the load pass answered a yield outside its shape'
	}
}
