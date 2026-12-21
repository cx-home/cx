module main

import code

// map_put_replace_fold_test.v — https://github.com/cx-home/cx-core-code/issues/411
// (DESIGN-411, design-core402a): a `$map-put` of a key ALREADY in a wide map
// answered a whole copy of the map's entries with one slot changed
// (cx-core-data map_replace_present), so a fold of n replacing puts was
// quadratic — at 12,000 keys about 70 B times the key count a put, 146.6 G
// instructions against 0.65 G for 12,000 new keys. The fold below is the
// issue's micro (`existing` / `newbig`: 200 puts a page folded into the run's
// map), counted with [$perf:count] — bytes allocated on the calling thread,
// never time:
//
//   - bytes a put of `existing` at 12,000 keys at most 1.5x those of `newbig`
//     at 12,000;
//   - bytes a put of `existing` at 12,000 at most 1.2x its own at 2,400 (a
//     put's cost does not grow with the map).
//
// And the answer is today's: same keys, values and order as the map rebuilt
// by ?to-map, the map the fold started from still reads its own values, and a
// second put from an older value of the fold answers its own map.

const mr_lib = "[?lib 'cx-stdlib/perf' as=perf] "

// mr_keys: n keys `<pfx><100000 + i>`, i = 1 .. n
const mr_defs = '[?def keys (\$pfx \$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat \$pfx [\$string [+ 100000 \$i]]]]]]] ' +
	'[?def fold (\$m \$ks \$n) [?reduce [?to-sequence [\$range 1 [/ \$n 200]]] ' +
	'[using [?fn (\$acc \$p) [?let [= \$lo [+ [* [- \$p 1] 200] 1]] ' +
	'[?reduce [?to-sequence [\$range \$lo [+ \$lo 199]]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] "sha2-256:y"]]] [init \$acc]]]]] ' +
	'[init \$m]]] '

fn mr_eval(src string) string {
	out := code.eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

fn mr_attr(rendered string, name string) i64 {
	key := ' ${name}='
	i := rendered.index(key) or { panic('no ${name} in ${rendered}') }
	rest := rendered[i + key.len..]
	mut j := 0
	for j < rest.len && (rest[j].is_digit() || rest[j] == `-`) {
		j++
	}
	return rest[..j].i64()
}

// mr_bytes: bytes allocated by the fold of n puts into the n-key map —
// `existing` puts its own keys again, `newbig` n new keys
fn mr_bytes(n int, mode string) i64 {
	puts := if mode == 'existing' { '\$ks' } else { '\$ns' }
	src := mr_lib + mr_defs +
		'[?let [= \$n ${n}] [= \$ks [\$keys "vendor/records/" \$n]] [= \$ns [\$keys "vendor/other/" \$n]] ' +
		'[= \$m0 [?to-map [?zip \$ks [?for [in \$k \$ks] [yield "sha2-256:x"]]]]] ' +
		'[= \$w [\$fold \$m0 \$ks 400]] ' + // warm: a def's first call fills its caches
		'[\$perf:count [?fn () [\$fold \$m0 ${puts} \$n]]]]'
	r := mr_eval(src)
	assert r.starts_with('[perf-count'), r
	return mr_attr(r, 'bytes')
}

fn test_411_a_replacing_put_costs_what_a_new_key_costs_and_does_not_grow_with_the_map() {
	e2 := mr_bytes(2400, 'existing')
	e12 := mr_bytes(12000, 'existing')
	n12 := mr_bytes(12000, 'newbig')
	pe2 := f64(e2) / 2400.0
	pe12 := f64(e12) / 12000.0
	pn12 := f64(n12) / 12000.0
	println('map_put_replace_fold: bytes a put — existing 2,400: ${pe2:.1f}, existing 12,000: ${pe12:.1f}, newbig 12,000: ${pn12:.1f} (existing/newbig ${pe12 / pn12:.2f}x, existing 12,000/2,400 ${pe12 / pe2:.2f}x)')
	assert pe12 <= 1.5 * pn12, 'existing 12,000 at ${pe12:.1f} B a put is ${pe12 / pn12:.2f}x newbig (${pn12:.1f}); the bar is 1.5x'
	assert pe12 <= 1.2 * pe2, 'existing 12,000 at ${pe12:.1f} B a put is ${pe12 / pe2:.2f}x its own at 2,400 (${pe2:.1f}); the bar is 1.2x'
}

// the fold's answer, with a value of its own for every put, against the map
// ?to-map rebuilds: keys, values, order and canonical text. Put i of the
// second fold goes to key (7i mod 2400) + 1, so key j's last put is
// i = 343 (j - 1) mod 2400 (343 = 7's inverse mod 2400), 2400 for 0.
fn test_411_the_fold_answers_the_rebuilt_map() {
	src := mr_defs +
		'[?def vfold (\$m \$ks \$n \$tag) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks [+ [% [* \$i 7] \$n] 1]] [\$concat \$tag [\$string \$i]]]]] [init \$m]]] ' +
		'[?let [= \$n 2400] [= \$ks [\$keys "vendor/records/" \$n]] ' +
		'[= \$m0 [?to-map [?zip \$ks [?for [in \$k \$ks] [yield "sha2-256:x"]]]]] ' +
		'[= \$mid [\$vfold \$m0 \$ks 1000 "a"]] ' +
		'[= \$r [\$vfold \$mid \$ks \$n "b"]] ' +
		'[= \$want [?to-map [?zip \$ks [?for [in \$j [\$range 1 \$n]] [yield [\$concat "b" [\$string [?let [= \$q [% [* [- \$j 1] 343] \$n]] [?if [= \$q 0] [then \$n] [else \$q]]]]]]]]]] ' +
		'[= \$b2 [\$map-put \$mid [\$nth \$ks 8] "second"]] ' +
		'[= \$b3 [\$map-put \$mid [\$nth \$ks 9] "third"]] ' +
		'[\$concat [\$string [= \$r \$want]] "|" [\$string [= [\$map-keys \$r] \$ks]] "|" ' +
		'[\$string [= [\$string \$r] [\$string \$want]]] "|" [\$string [\$count [\$map-keys \$r]]] "|" ' +
		'[\$map-get \$m0 [\$nth \$ks 8]] "|" [\$map-get \$mid [\$nth \$ks 8]] "|" ' +
		'[\$map-get \$b2 [\$nth \$ks 8]] "|" [\$map-get \$b2 [\$nth \$ks 9]] "|" ' +
		'[\$map-get \$b3 [\$nth \$ks 8]] "|" [\$map-get \$b3 [\$nth \$ks 9]] "|" ' +
		'[\$map-get \$r [\$nth \$ks 8]]]]'
	r := mr_eval(src)
	println('map_put_replace_fold: ${r}')
	// \$mid's fold puts key (7i mod 1000) + 1: key 8 at i = 1 (a1), key 9 at
	// i = 144 (7 x 144 = 1008); the second fold puts key 8 at i = 1 (b1)
	assert r.trim('\'"') == 'true|true|true|2400|sha2-256:x|a1|second|a144|a1|third|b1', r
}
