module code

import os

// fused_probe_share_test.v — cx-core-code#309 piece 101 (probe_share; TPC-H q07, q10, q05 and
// q08, cx build --native): a [where [$present [$map:get M $r.F]]] over a lazy map with a hashed
// table kept beside it (a [?for-map]'s: q07's $ordn, 120,000 order keys) planned its probe by
// counting the table's slots and inserting every key again into a table of the probe's own
// (sp_probe_kept) — on the caller's thread: sp_probe_kept 35 and sp_make_dense 17 of the caller's
// ~150 query samples in a profile of q07 x20 (cell box-p-cea39, cx build --native, box-p arm64).
// The kept table is already an open-addressed table of the same keys under the same hash
// (fm_hash, the next slot on a collision), so the probe now shares its key slots and mask and
// derives each slot's state (no key, a value, a value that reads absent) in one walk of the
// table's slots, where it also reads the keys' range for the probe's direct table
// (g_sp_kept_shared counts the probes planned so). g_sp_share_off (CX_FUSED_PROBE_SHARE=0): every
// key inserted again, as before. Every answer the walker's on 1, 4 and 16 workers, on and off.

fn fps_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,nm,p'
	mut x := u64(309101)
	names := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ok: one key of each four values; fk: a key of the same kind, one in nine past the last
		fk := int(r[0] % u64(rows + rows / 8)) * 4 + 1
		sb << '${i * 4 + 1},${fk},${r[1] % 7 + 10},${names[r[2] % 5]},${f64(r[3] % 100000) / 100.0:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fps_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fps_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], fok: [cast \$r.fk :int], fwk: [* [cast \$r.fk :int] 1000000], t: [cast \$r.t :int], nm: \$r.nm, p: [cast \$r.p :float]}]]]\n" +
		// every key (a table by key), two keys in seven (a hash), keys far apart (a hash)
		'      [= \$all [?for-map [in \$x \$o] [yield-map \$x.ok \$x.t]]]\n' +
		'      [= \$nat [?for-map [in \$x \$o] [where [< \$x.t 12]] [yield-map \$x.ok \$x.nm]]]\n' +
		'      [= \$num [?for-map [in \$x \$o] [where [> \$x.t 12]] [yield-map \$x.ok \$x.t]]]\n' +
		'      [= \$far [?for-map [in \$x \$o] [where [< \$x.t 13]] [yield-map \$x.wk \$x.nm]]]\n'
}

fn test_a_presence_probe_shares_the_kept_tables_key_slots() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-share-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_share_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fps_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fps_head(p)
	g := '[= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/q], n: \$count}]]]'
	progs := {
		'all':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$all \$c.fok]]] ' + g
		'nat':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$nat \$c.fok]]] ' + g
		'num':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$num \$c.fok]]] ' + g
		'far':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$far \$c.fwk]]] ' + g
		'not':   '[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$nat \$c.fok]]]] ' + g
		'notf':  '[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$far \$c.fwk]]]] ' + g
		'nota':  '[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$all \$c.fok]]]] ' + g
		'two':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$nat \$c.fok]]] [where [not [\$present [\$map:get \$num \$c.ok]]]] ' + g
		// a selection
		'sel':   '[\$count [?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$num \$c.fok]]] [where [< \$c.t 15]] [yield {ok: \$c.ok, t: \$c.t}]]]]'
		// q07's $ordn: a lookup-valued map under the [where] that keeps the rows its lookup holds,
		// probed and read
		'q07':   '[?let [= \$m [?for-map [in \$x \$o] [where [\$present [\$map:get \$nat \$x.fok]]] [yield-map \$x.ok [\$map:get \$nat \$x.fok]]]]\n  [?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$m \$c.fok]]] [= \$q \$c.p] [group-by [\$map:get \$m \$c.fok]] [order-by \$key] [yield {nm: \$key, s: [\$sum \$group/q], n: \$count}]]]]'
		// the probe, then a read that needs the map's entries
		'vals':  '([?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$num \$c.fok]]] ' + g + ', [\$count \$num], [\$map:get \$num 9], [\$map:get \$nat 13])'
	}
	// the probes of a hashed kept table (two keys in seven, keys far apart); \$num's four keys in
	// seven lie ~7 apart, under fm_dir_span: its table is indexed by the key (lk.dir), not hashed
	hashed := ['nat', 'far', 'notf']
	for name, q in progs {
		prog := head + '  ' + q + ']'
		walk := fps_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_sp_share_off = off
			for workers in [1, 4, 16] {
				g_fused_workers = workers
				before := g_sp_kept_shared
				fused := fps_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off {
					assert g_sp_kept_shared == before, '${name} on ${workers} off: the probe shared the kept table\'s slots'
				} else if name in hashed {
					assert g_sp_kept_shared > before, '${name} on ${workers}: every key was inserted again'
				}
			}
		}
	}
}
