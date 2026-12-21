module code

import os

// fused_pres_fill_test.v — cx-core-code#309 piece 137 (pres_fill; cx pivots TPC-H q21, cx build
// --native): a [?for-map] of an int key to `true` is a presence table (fm_pres_of): its keys are
// read on the workers (piece 80), but the table of one state a key value — q21's $final: 729,000
// finished order keys of 1 .. 6,000,000, 6 MB — was zero-filled and written on the caller's
// thread, the keys' own array zero-filled before the workers wrote it: fm_pres_of 27 of q21's
// ~335 window samples on the caller x30, 14 of them zero-filling (cell box-p-cea53, box-p arm64).
// When the workers' ranges of kept rows hold key ranges apart from each other (keys that ascend
// with the rows: a table loaded in key order), each worker now zeroes and writes its own part of
// the table and reads a key twice there.
//
// The cases: 150,000 rows keyed `ok` (ascending, four of each 32 values), a map of every row and
// of the rows a [where] keeps, probed by a random key column; `rk` (the same count of distinct
// keys in no order: the ranges overlap, the caller's fill stands); a key twice inside one range
// and a key twice across ranges (the walker's refusal). Each answer the walker's on 0, 1, 2, 4
// and 7 workers, on and off (g_fm_pres_fill_off); g_fm_pres_fill counts the tables the workers
// filled.

fn fpf_csv(rows int, dup int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,rk,ck,p,t,st'
	mut x := u64(309137)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		mut ok := (i / 4) * 32 + i % 4 + 1
		if dup == 1 && i == rows - 7 {
			// the key of the row before: twice inside the last range
			ok = ((i - 1) / 4) * 32 + (i - 1) % 4 + 1
		} else if dup == 2 && i == rows - 7 {
			// the first row's key: twice across ranges
			ok = 1
		}
		rk := i64((u64(i) * 7919) % u64(rows)) * 3 + 1
		st := if dup == 0 && r[0] % 2 == 0 { 'O' } else { 'F' }
		sb << '${ok},${rk},${r[0] % u64(rows * 8) + 1},${r[1] % 9000 + 100},${r[2] % 7 + 10},${st}'
	}
	return sb.join('\n') + '\n'
}

fn fpf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fpf_head(p string, key string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], rk: [cast \$r.rk :int], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int], st: \$r.st}]]]\n      [= \$f [?for-map [in \$x \$o] [where [= \$x.st \"F\"]] [yield-map \$x.${key} true]]]\n      [= \$all [?for-map [in \$x \$o] [yield-map \$x.${key} true]]]\n"
}

fn test_a_presence_table_of_keys_in_row_order_is_filled_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pres-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_pres_fill_off = false
	}
	caps_set_all()
	effects_trace_disable()
	grp := '[= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
	probes := {
		'kept':  '[?to-array [?for [in \$c \$o] [where [> \$c.p 4000]] [where [\$present [\$map:get \$f \$c.ck]]] ${grp}'
		'not':   '[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$f \$c.ck]]]] ${grp}'
		'every': '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$all \$c.ck]]] ${grp}'
		'count': '[\$count \$f]'
	}
	for dup in [0, 1, 2] {
		p := os.join_path(dir, 'o${dup}.csv')
		os.write_file(p, fpf_csv(150000, dup)) or { panic(err) }
		for key in ['ok', 'rk'] {
			if dup > 0 && key == 'rk' {
				continue
			}
			head := fpf_head(p, key)
			for name, q in probes {
				if dup > 0 && name != 'kept' {
					continue
				}
				prog := head + '  ' + q + ']'
				walk := fpf_eval(prog, true)
				if dup == 0 {
					assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
				}
				for off in [false, true] {
					g_fm_pres_fill_off = off
					for workers in [0, 1, 2, 4, 7] {
						g_fused_workers = workers
						before := g_fm_pres_fill
						fused := fpf_eval(prog, false)
						assert walk == fused, '${key} ${name} dup ${dup} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
						made := g_fm_pres_fill - before
						if off || workers == 1 || key == 'rk' || dup == 2 {
							assert made == 0, '${key} ${name} dup ${dup} on ${workers} off ${off}: ${made} presence tables filled on the workers'
						} else if workers >= 2 && dup == 0 && name != 'count' {
							assert made > 0, '${key} ${name} on ${workers}: no presence table was filled on the workers'
						}
					}
				}
			}
		}
	}
}
