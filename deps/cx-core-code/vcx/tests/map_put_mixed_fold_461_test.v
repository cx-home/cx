module main

import code

// map_put_mixed_fold_461_test.v — https://github.com/cx-home/cx-core-code/issues/461
// (keeper read, core-seat-12131515q): a wide string map in the VALUED chunked
// store (cx-core-data map_chunk_store.v) answers a put of a PRESENT key by a
// contiguous copy of its entries (map_replace_present: entries(), a copy,
// map_growable), once a growth step; a fold that mixes present and absent puts
// must stay linear. The fold: a 12,000-key map built by 12,000 $map-puts, then
// 12,000 puts alternating a present key (a new value) and a new key, counted
// with [$perf:count] (bytes allocated and instructions on the calling thread):
//
//   - bytes and instructions a put of the mixed fold at most 1.5x what core
//     main e3bc5f7d2 + data a5ed6af read for the same fold (mf_main_bytes /
//     mf_main_instr, box-p);
//   - bytes a put of the mixed fold at 12,000 at most 1.2x its own at 2,400 (a
//     put's cost does not grow with the map).
//
// And the answer: every key reads the value its last put gave.

const mf_lib = "[?lib 'cx-stdlib/perf' as=perf] "

const mf_defs = '[?def keys (\$pfx \$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat \$pfx [\$string [+ 100000 \$i]]]]]]] ' +
	'[?def build (\$ks \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] "sha2-256:x"]]] [init {}]]] ' +
	// put i: odd i -> present key ks[(i+1)/2] gets "sha2-256:y<i>"; even i -> new key ns[i/2]
	'[?def mixed (\$m \$ks \$ns \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) ' +
	'[?if [= [% \$i 2] 1] [then [\$map-put \$a [\$nth \$ks [/ [+ \$i 1] 2]] [\$concat "sha2-256:y" [\$string \$i]]]] ' +
	'[else [\$map-put \$a [\$nth \$ns [/ \$i 2]] "sha2-256:z"]]]]] [init \$m]]] '

// the main read (core e3bc5f7d2 + data a5ed6af, box-p): bytes and instructions
// a put of the 12,000 mixed fold
const mf_main_bytes = 615.4
const mf_main_instr = 76752.0

fn mf_eval(src string) string {
	out := code.eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

fn mf_attr(rendered string, name string) i64 {
	key := ' ${name}='
	i := rendered.index(key) or { panic('no ${name} in ${rendered}') }
	rest := rendered[i + key.len..]
	mut j := 0
	for j < rest.len && (rest[j].is_digit() || rest[j] == `-`) {
		j++
	}
	return rest[..j].i64()
}

// mf_count: [bytes, instructions] of the mixed fold of n puts into the n-key map
fn mf_count(n int) (i64, i64) {
	src := mf_lib + mf_defs +
		'[?let [= \$n ${n}] [= \$ks [\$keys "vendor/records/" \$n]] [= \$ns [\$keys "vendor/other/" \$n]] ' +
		'[= \$m0 [\$build \$ks \$n]] ' + '[= \$w [\$mixed [\$build \$ks 400] \$ks \$ns 400]] ' + // warm: a def's first call fills its caches
		'[\$perf:count [?fn () [\$mixed \$m0 \$ks \$ns \$n]]]]'
	r := mf_eval(src)
	assert r.starts_with('[perf-count'), r
	return mf_attr(r, 'bytes'), mf_attr(r, 'instructions')
}

fn test_461_a_mixed_present_and_absent_fold_stays_linear() {
	b2, _ := mf_count(2400)
	b12, i12 := mf_count(12000)
	pb2 := f64(b2) / 2400.0
	pb12 := f64(b12) / 12000.0
	pi12 := f64(i12) / 12000.0
	println('map_put_mixed_fold_461: a put of the mixed fold — bytes 2,400: ${pb2:.1f}, bytes 12,000: ${pb12:.1f}, instructions 12,000: ${pi12:.0f} (main: ${mf_main_bytes:.1f} B, ${mf_main_instr:.0f} instructions)')
	assert pb12 <= 1.2 * pb2, 'a mixed put at 12,000 allocates ${pb12:.1f} B, ${pb12 / pb2:.2f}x its own at 2,400 (${pb2:.1f}); the bar is 1.2x'
	if mf_main_bytes > 0 {
		assert pb12 <= 1.5 * mf_main_bytes, 'a mixed put at 12,000 allocates ${pb12:.1f} B, ${pb12 / mf_main_bytes:.2f}x main (${mf_main_bytes:.1f}); the bar is 1.5x'
		assert pi12 <= 1.5 * mf_main_instr, 'a mixed put at 12,000 takes ${pi12:.0f} instructions, ${pi12 / mf_main_instr:.2f}x main (${mf_main_instr:.0f}); the bar is 1.5x'
	}
}

fn test_461_the_mixed_fold_answers_each_key_its_last_value() {
	src := mf_defs +
		'[?let [= \$n 9000] [= \$ks [\$keys "r/" \$n]] [= \$ns [\$keys "o/" \$n]] [= \$m [\$mixed [\$build \$ks \$n] \$ks \$ns \$n]] ' +
		'[\$concat [\$string [\$count [\$map-keys \$m]]] [\$concat "," [\$concat [\$map-get \$m [\$nth \$ks 1]] [\$concat "," [\$concat [\$map-get \$m [\$nth \$ks 4500]] [\$concat "," [\$concat [\$map-get \$m [\$nth \$ks 4501]] [\$concat "," [\$map-get \$m [\$nth \$ns 4500]]]]]]]]]]]'
	r := mf_eval(src).trim("'")
	// put 1 -> ks[1], put 8999 -> ks[4500]; ks[4501] is never put again; put 9000 -> ns[4500]
	assert r == '13500,sha2-256:y1,sha2-256:y8999,sha2-256:x,sha2-256:z', 'the mixed fold answers ${r}'
}
