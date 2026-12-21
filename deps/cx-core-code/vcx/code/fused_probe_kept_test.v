module code

import os

// fused_probe_kept_test.v — cx-core-code#309 (cx pivots TPC-H q07, q05 and q08, cx build
// --native): a [where [$present [$map:get M $r.F]]] over a map the fused passes answered lazily
// with its lookup table beside it (a [?for-map]'s, a grouping's [?to-map]) reads that table: a
// key the table holds with a value is present, every other absent — what [$map:get M $r.F] as a
// lookup column already reads. The probe was planned from the map's entries instead (sp_probe_of:
// map_node().entries()), which made the lazy map's every entry and its index on the caller's
// thread — the work the lazy map exists to skip: q07 at SF1 on box-p (cell box-p-cea22, core
// f4ba9937, 1 ms samples) spent 11 of the caller's 25 query ms there for $ordn (fm_entries 10
// under MapLazy.built under sp_probe_of). The answers stay the walker's bytes on 1 and 4 workers:
// a table by key and a hash, a text, an int and a lookup's values, [not …], two probes, a
// selection and a grouping.

fn fpk_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,nm,p'
	mut x := u64(309034)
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

fn fpk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fpk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], fok: [cast \$r.fk :int], fwk: [* [cast \$r.fk :int] 1000000], t: [cast \$r.t :int], nm: \$r.nm, p: [cast \$r.p :float]}]]]\n" +
		// every key (a table by key), two keys in seven (a hash), keys far apart (a hash)
		'      [= \$all [?for-map [in \$x \$o] [yield-map \$x.ok \$x.t]]]\n' +
		'      [= \$nat [?for-map [in \$x \$o] [where [< \$x.t 12]] [yield-map \$x.ok \$x.nm]]]\n' +
		'      [= \$num [?for-map [in \$x \$o] [where [> \$x.t 12]] [yield-map \$x.ok \$x.t]]]\n' +
		'      [= \$far [?for-map [in \$x \$o] [where [< \$x.t 13]] [yield-map \$x.wk \$x.nm]]]\n'
}

fn test_a_presence_probe_reads_the_lazy_maps_kept_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_kept_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fpk_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fpk_head(p)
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
	for name, q in progs {
		prog := head + '  ' + q + ']'
		walk := fpk_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_sp_kept_probes
			fused := fpk_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_sp_kept_probes > before, '${name} on ${workers}: the probe was planned from the map\'s entries'
		}
		// the switch: the map's entries, the same bytes
		g_sp_kept_off = true
		g_fused_workers = 4
		before := g_sp_kept_probes
		fused := fpk_eval(prog, false)
		g_sp_kept_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_sp_kept_probes == before, '${name} off: the kept table was read'
	}
}
