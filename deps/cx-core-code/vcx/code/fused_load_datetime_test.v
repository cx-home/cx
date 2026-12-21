module code

import os

// fused_load_datetime_test.v — cx-core-code#298 / cx-core-code#299 (cx pivots verbs, cx interpreted;
// report card matches pivots-pivot-verb and pivots-resample-verb): a CSV load whose record carries a
// field read as [$time:parse-datetime $r.F] is a column load too (fused_load_*.v), its cells written
// as the datetime's ISO text — the text the time verb answers, so a canonical cell (the form the verb
// writes back) is kept as read and any other form is written as the verb writes it.
//
// The cards' programs (box-p-rc07 / rc08, 1e7 rows): the load of {g, k, ts: [$time:parse-datetime $r.ts],
// v} ran on the reader's builder walk, a frame and a node per field, ~85 % of the whole process (p1
// pivot 18,958 ms vs pandas 5,889 ms; r2 as-of join 21,084 ms vs 7,105 ms). The same load with ts read
// as text took the column load (box-2, 1e6 rows: 2.65 s -> 0.05 s).
//
// The cases: the loaded list, a pivot, a resample and an as-of join over it, each answered as the
// walker answers, on one thread and on 4 and 7 byte ranges; cells in every form the verb reads (Z,
// an offset, zoneless, a fraction, a space or lower-case separator, unpadded fields, a date only)
// load as the verb writes them; a cell the verb refuses leaves the load to the walker (its [err]);
// a `time` alias that names another library is not the verb.

fn fdt_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fdt_csv(rows int, odd bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'g,k,ts,v'
	mut x := u64(298299)
	forms := ['2024-01-01T00:00:00+05:30', '2024-01-01T00:00:00', '2024-01-01T00:00:00.500Z',
		'2024-01-01 00:00:00Z', '2024-01-01t00:00:00z', '2024-1-1T0:0:0Z', '2024-01-02',
		'2024-01-01T00:00:00.120000000-04:00', '2024-01-01T00:00Z']
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		day := 1 + (i / 86400) % 28
		h := (i / 3600) % 24
		m := (i / 60) % 60
		s := i % 60
		mut ts := '2024-02-${day:02}T${h:02}:${m:02}:${s:02}Z'
		if odd && i % 97 == 5 {
			ts = forms[(i / 97) % forms.len]
		}
		sb << '${r % 50 + 1},c${r % 7:03},${ts},${f64(r % 100003) / 7.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn fdt_quotes(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'g,ts,q'
	mut x := u64(299298)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		i := r % 70000
		sb << '${r % 50 + 1},2024-02-${1 + (i / 86400) % 28:02}T${(i / 3600) % 24:02}:${(i / 60) % 60:02}:${i % 60:02}Z,${r % 1000}'
	}
	return sb.join('\n') + '\n'
}

fn test_a_load_with_a_parse_datetime_field_reads_into_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-load-dt-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	files := {
		'canonical': fdt_csv(70000, false)
		'forms':     fdt_csv(70000, true)
		'refuses':   fdt_csv(70000, false).replace('2024-02-01T00:00:09Z', '2024-02-30T00:00:09Z')
	}
	pq := os.join_path(dir, 'q.csv')
	os.write_file(pq, fdt_quotes(9000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], k: \$r.k, ts: [\$time:parse-datetime \$r.ts], v: [cast \$r.v :float]}]]]'
	queries := {
		'list':     '\$d'
		'pivot':    '[\$table:pivot \$d {index: "g", columns: "k", values: "v", agg: :sum}]'
		'resample': '[\$table:resample \$d {on: "ts", every: 24h, agg: {v: :mean}, partition: "g"}]'
		'asof':     '[?let [= \$y [?for [in \$r [\$csv:rows [\$io:open "${pq}" "r"]]] [yield {g: [cast \$r.g :int], ts: [\$time:parse-datetime \$r.ts], q: [cast \$r.q :float]}]]] [\$table:asof-join \$d \$y {on: "ts", by: "g"}]]'
	}
	for workers in [0, 4, 7] {
		g_fused_workers = workers
		for fname, body in files {
			path := os.join_path(dir, '${fname}.csv')
			os.write_file(path, body) or { panic(err) }
			for qname, q in queries {
				if fname == 'forms' && qname != 'list' && qname != 'pivot' {
					continue // mixed zones: the list and the pivot carry the forms
				}
				prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/time' as=time]\n[?lib 'cx-stdlib/table' as=table]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${q}]"
				walk := fdt_eval(prog, true)
				before := g_fused_load_runs
				fused := fdt_eval(prog, false)
				ran := g_fused_load_runs - before
				// the as-of join's quotes are a second load of the same shape
				want := u64(if fname != 'refuses' { 1 } else { 0 }) + u64(if qname == 'asof' { 1 } else { 0 })
				assert walk == fused, '${fname} ${qname} on ${workers} ranges: the load answers differently from the walker'
				assert ran == want, '${fname} ${qname} on ${workers} ranges: the load pass ran ${ran} times'
				if fname != 'refuses' {
					assert !walk.starts_with('ERR '), '${fname} ${qname}: ${walk}'
				}
			}
		}
	}
	g_fused_workers = 0
	// a `time` alias of another library: not the verb, the walker answers
	path := os.join_path(dir, 'canonical.csv')
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=time]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n  [?for [in \$r \$x] [yield {g: \$r.g, ts: [\$time:upper \$r.ts]}]]]"
	walk := fdt_eval(prog, true)
	before := g_fused_load_runs
	fused := fdt_eval(prog, false)
	assert walk == fused
	assert g_fused_load_runs == before, 'a strings call through a `time` alias took the load pass'
}

// the verb's own reading: every form above writes as time:parse-datetime writes it, and a canonical
// cell is kept as read (no new text).
fn test_parse_datetime_text_writes_as_the_verb() {
	for s, want in {
		'2024-02-01T00:00:09Z':                '2024-02-01T00:00:09Z'
		'2024-01-01T00:00:00+05:30':           '2024-01-01T00:00:00+05:30'
		'2024-01-01T00:00:00':                 '2024-01-01T00:00:00'
		'2024-01-01T00:00:00.500Z':            '2024-01-01T00:00:00.500Z'
		'2024-01-01 00:00:00Z':                '2024-01-01T00:00:00Z'
		'2024-01-01t00:00:00z':                '2024-01-01T00:00:00Z'
		'2024-1-1T0:0:0Z':                     '2024-01-01T00:00:00Z'
		'2024-01-02':                          '2024-01-02T00:00:00'
		'2024-01-01T00:00:00.120000000-04:00': '2024-01-01T00:00:00.120-04:00'
		'2024-01-01T00:00Z':                   '2024-01-01T00:00:00Z'
	} {
		got := time_parse_datetime_text(s) or { 'NONE' }
		assert got == want, '${s}: ${got}'
		// the verb's reading before this file: parse, then write the parsed datetime
		dt := parse_datetime_iso(s) or {
			d := parse_date_iso(s) or { panic(s) }
			TDateTime{
				...d
				zoneless: true
			}
		}
		assert got == dt.iso_string(), '${s}: ${got} vs ${dt.iso_string()}'
	}
	for bad in ['2024-02-30T00:00:09Z', '2024-13-01T00:00:00Z', '2024-01-01T24:00:00Z', 'x', '',
		'2024-01-01T00:00:00Q', '20x4-01-01T00:00:00Z', '2024-01-01T00:00:6xZ', '2024-0a-01T00:00:00',
		'2023-02-29T00:00:00Z'] {
		if got := time_parse_datetime_text(bad) {
			assert false, '${bad}: ${got}'
		}
	}
	// the canonical form is the input itself, no new text
	s := '2024-02-01T00:00:09Z'.clone()
	got := time_parse_datetime_text(s) or { '' }
	assert got.str == s.str
}
