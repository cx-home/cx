module code

// map_put_fold_inplace_461_test.v — https://github.com/cx-home/cx-core-code/issues/461
// (RULING 09:23 ET 12-16: the in-place reduce accumulator). The issue's fold,
// `[?reduce [?to-sequence [$range 1 $n]] [using [?fn ($a $i) [$map-put $a
// [$nth $ks $i] [$nth $vs $i]]]] [init {}]]`, made a new map node every put
// (48 B: the old one dropped at once) and built the 12,000-item sequence it
// walks (48 B a step). The step hands its accumulator once, to the put, so the
// node the fold's previous put answered is held by nothing else: an absent key
// appends to it in place. A [?to-sequence [$range …]] source is walked as the
// bare range is.
//   a — the fold: at most 230 B a put (296 before: core ec82ae6ba + data
//       a49bf04)
//   b — the answers do not change: the init map and any map the step did not
//       make keep their members; two folds from one init answer two maps; a
//       fold past 4,096 members (the valued chunked store) reads every value
//       in insertion order; [?scan]'s intermediate maps keep their sizes
//   d — a fold that puts its own keys again (replacements through the
//       replace log, recorded on the fold's own map in place) reads its last
//       values, and its init keeps its own
//   c — a fold over [?to-sequence [$range lo hi step?]] answers what the fold
//       over the bare range answers, and builds no item a step (at most 16 B
//       a step over a step that allocates nothing)
import cx

const mfi_lib = "[?lib 'cx-stdlib/perf' as=perf] "

const mfi_defs =
	'[?def keys (\$pfx \$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat \$pfx [\$string [+ 100000 \$i]]]]]]] ' +
	'[?def vals (\$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat "v" [\$string [* 7 \$i]]]]]]] ' + '[?def fold (\$m0 \$ks \$vs \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] [\$nth \$vs \$i]]]] [init \$m0]]] ' +
	'[?def sumseq (\$lo \$hi \$st) [?reduce [?to-sequence [\$range \$lo \$hi \$st]] [using [?fn (\$a \$i) [+ [* \$a 3] \$i]]] [init 0]]] ' +
	'[?def sumrng (\$lo \$hi \$st) [?reduce [\$range \$lo \$hi \$st] [using [?fn (\$a \$i) [+ [* \$a 3] \$i]]] [init 0]]] ' +
	'[?def idseq (\$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) \$a]] [init 0]]] '

fn mfi_eval(src string) string {
	out := eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

fn mfi_attr(rendered string, name string) i64 {
	key := ' ${name}='
	i := rendered.index(key) or { panic('no ${name} in ${rendered}') }
	rest := rendered[i + key.len..]
	mut j := 0
	for j < rest.len && (rest[j].is_digit() || rest[j] == `-`) {
		j++
	}
	return rest[..j].i64()
}

fn test_a_the_fold_bytes_a_put() {
	n := 12000
	src := mfi_lib + mfi_defs +
		'[?let [= \$n ${n}] [= \$ks [\$keys "o-" \$n]] [= \$vs [\$vals \$n]] [= \$w [\$fold {} \$ks \$vs 400]] ' +
		'[\$perf:count [?fn () [\$fold {} \$ks \$vs \$n]]]]'
	r := mfi_eval(src)
	assert r.starts_with('[perf-count'), r
	b := mfi_attr(r, 'bytes') / i64(n)
	println('461 inplace a: the fold of ${n} map-puts allocates ${b} B a put (bar 230)')
	assert b <= 230, 'a: the fold of ${n} map-puts allocates ${b} B a put (bar 230): a new map node a put, the walked sequence built'
}

fn test_b_the_answers_do_not_change() {
	// the init: a grown 100-member map, read after two folds from it
	r := mfi_eval(mfi_defs + '[?let [= \$ks [\$keys "o-" 9000]] [= \$vs [\$vals 9000]] ' +
		'[= \$m0 [\$fold {} [\$keys "i-" 100] [\$vals 100] 100]] ' +
		'[= \$m1 [\$fold \$m0 \$ks \$vs 9000]] [= \$m2 [\$fold \$m0 \$ks \$vs 50]] ' +
		'[\$concat [\$string [\$map-size \$m0]] " " [\$string [\$map-size \$m1]] " " [\$string [\$map-size \$m2]] " " ' +
		'[\$string [\$map-contains \$m0 "o-100001"]] " " [\$map-get \$m1 "o-109000"] " " [\$map-get \$m1 "o-104097"] " " ' +
		'[\$map-get \$m2 "o-100050"] " " [\$string [\$map-contains \$m2 "o-100051"]] " " [\$map-get \$m1 "i-100100"] " " ' +
		'[\$nth [\$map-keys \$m1] 101] " " [\$nth [\$map-keys \$m1] 9100]]]')
	assert r == "'100 9100 150 false v63000 v28679 v350 false v700 o-100001 o-109000'", 'b: ${r}'
	// every value of the 9,000-member fold, in insertion order
	r2 := mfi_eval(mfi_defs +
		'[?let [= \$ks [\$keys "o-" 9000]] [= \$vs [\$vals 9000]] [= \$m [\$fold {} \$ks \$vs 9000]] ' +
		'[\$string [?reduce [\$range 1 9000] [using [?fn (\$c \$i) [?if [= [\$map-get \$m [\$nth \$ks \$i]] [\$nth \$vs \$i]] [then [+ \$c 1]] [else \$c]]]] [init 0]]]]')
	assert r2 == "'9000'" || r2 == '9000', 'b: every value: ${r2}'
	// [?scan]'s intermediate maps (no transient fold) keep their sizes
	r3 := mfi_eval(mfi_defs + '[?let [= \$ks [\$keys "o-" 200]] ' +
		'[= \$s [?to-sequence [?scan [?to-sequence [\$range 1 200]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] \$i]]] [init {}]]]] ' +
		'[\$concat [\$string [\$map-size [\$nth \$s 70]]] " " [\$string [\$map-size [\$nth \$s 201]]]]]')
	assert r3 == "'69 200'", 'b: scan: ${r3}'
}

fn test_c_a_sequence_of_a_range_folds_as_the_range() {
	for rg in ['1 10 3', '1 10 1', '5 1 1', '10 1 -2', '3 3 1', '-4 4 2'] {
		a := mfi_eval(mfi_defs + '[\$sumseq ${rg}]')
		b := mfi_eval(mfi_defs + '[\$sumrng ${rg}]')
		assert a == b, 'c: [?to-sequence [\$range ${rg}]] folds to ${a}, the range to ${b}'
	}
	n := 12000
	r := mfi_eval(mfi_lib + mfi_defs +
		'[?let [= \$w [\$idseq 400]] [\$perf:count [?fn () [\$idseq ${n}]]]]')
	per := mfi_attr(r, 'bytes') / i64(n)
	println('461 inplace c: a fold over [?to-sequence [\$range 1 ${n}]] allocates ${per} B a step (bar 16)')
	assert per <= 16, 'c: a fold over [?to-sequence [\$range]] allocates ${per} B a step (bar 16): the sequence is built'
}

fn test_d_a_fold_replacing_its_own_keys() {
	// 300 keys put twice over (appends, then replacements through the replace
	// log on the fold's own map), from a 100-member init that must keep its own
	r := mfi_eval(mfi_defs +
		'[?let [= \$ks [\$keys "o-" 300]] [= \$m0 [\$fold {} [\$keys "i-" 100] [\$vals 100] 100]] ' +
		'[= \$m [?reduce [?to-sequence [\$range 1 600]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks [+ [% [- \$i 1] 300] 1]] [\$string \$i]]]] [init \$m0]]] ' +
		'[\$concat [\$string [\$map-size \$m]] " " [\$map-get \$m "o-100001"] " " [\$map-get \$m "o-100300"] " " [\$string [\$map-size \$m0]] " " ' +
		'[\$string [\$map-contains \$m0 "o-100001"]] " " [\$map-get \$m "i-100007"] " " [\$nth [\$map-keys \$m] 101]]]')
	assert r == "'400 301 600 100 false v49 o-100001'", 'd: ${r}'
}
