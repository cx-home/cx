module code

// map_put_fold_churn_461_test.v — https://github.com/cx-home/cx-core-code/issues/461
// (RULING 05:19 ET 12-16: the bar's vmmap peak stays open, read on the put's
// churn). The issue's fold, a ?reduce of 12,000
// `[$map-put $a [$nth $ks $i] [$nth $vs $i]]` of short string keys to 73-byte
// values, keeps 68 B a member but allocated 431 B a put (box-p, core cbee0d2c7
// + data a49bf04): the rest is the fold's own working bytes.
//   a — a compiled `[$nth $s $i]` allocated a heap argument array a call
//       (~56 B): its arguments now sit in the caller's frame (the arm keeps
//       nothing of them). Bar: at most 16 B a call. (The arms fold ints, so
//       the ?fn compiles: a walked call still hands a builtin a heap copy.)
//   b — the issue's fold: at most 330 B a put (431 before).
//   c — map_native_put's own bytes a put, its argument frame reused: it built
//       the kind-qualified key `kind + NUL + image` on the heap (two strings)
//       for the index probe; it is built in the frame, as map:get's is, and
//       handed to the append. Bar: at most 225 B a put (235 before, 214 after).
import cx

const mfc_lib = "[?lib 'cx-stdlib/perf' as=perf] "

const mfc_defs =
	'[?def keys (\$pfx \$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat \$pfx [\$string [+ 100000 \$i]]]]]]] ' +
	'[?def vals (\$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat "sha2-256:" [\$string [* 1000003 \$i]] "0123456789012345678901234567890123456789012345678901234567890123"]]]]] ' + '[?def fold (\$ks \$vs \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] [\$nth \$vs \$i]]]] [init {}]]] ' +
	'[?def withnth (\$ks \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [?if [= [\$nth \$ks \$i] "q"] [then [+ \$a 1]] [else \$a]]]] [init 0]]] ' +
	'[?def nonth (\$ks \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [?if [= \$i 0] [then [+ \$a 1]] [else \$a]]]] [init 0]]] '

fn mfc_eval(src string) string {
	out := eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

fn mfc_attr(rendered string, name string) i64 {
	key := ' ${name}='
	i := rendered.index(key) or { panic('no ${name} in ${rendered}') }
	rest := rendered[i + key.len..]
	mut j := 0
	for j < rest.len && (rest[j].is_digit() || rest[j] == `-`) {
		j++
	}
	return rest[..j].i64()
}

// mfc_bytes: the bytes [$perf:count] reads for `call` (a call of the defs
// over $ks / $vs of n), after one warm call of 400
fn mfc_bytes(n int, call string, warm string) i64 {
	src := mfc_lib + mfc_defs +
		'[?let [= \$n ${n}] [= \$ks [\$keys "o-" \$n]] [= \$vs [\$vals \$n]] [= \$w ${warm}] ' +
		'[\$perf:count [?fn () ${call}]]]'
	r := mfc_eval(src)
	assert r.starts_with('[perf-count'), r
	return mfc_attr(r, 'bytes')
}

fn test_a_a_compiled_nth_allocates_no_argument_array() {
	n := 12000
	with := mfc_bytes(n, '[\$withnth \$ks \$n]', '[\$withnth \$ks 400]')
	without := mfc_bytes(n, '[\$nonth \$ks \$n]', '[\$nonth \$ks 400]')
	per := (with - without) / i64(n)
	println('461 a: a compiled [\$nth] ${per} B a call (fold ${with} B, without nth ${without} B; bar 16)')
	assert per <= 16, 'a: a compiled [\$nth \$s \$i] allocates ${per} B a call (bar 16): its argument array is on the heap'
}

fn test_b_the_issue_fold_bytes_a_put() {
	n := 12000
	b := mfc_bytes(n, '[\$fold \$ks \$vs \$n]', '[\$fold \$ks \$vs 400]') / i64(n)
	println('461 b: the fold of ${n} map-puts allocates ${b} B a put (bar 330)')
	assert b <= 330, 'b: the fold of ${n} [\$map-put \$a [\$nth \$ks \$i] [\$nth \$vs \$i]] allocates ${b} B a put (bar 330)'
	// the answer: every key reads its value
	r := mfc_eval(mfc_defs +
		'[?let [= \$ks [\$keys "o-" 5000]] [= \$vs [\$vals 5000]] [= \$m [\$fold \$ks \$vs 5000]] ' +
		'[\$concat [\$string [\$map-size \$m]] " " [\$map-get \$m "o-100001"] " " [\$map-get \$m "o-105000"] " " [\$string [\$map-contains \$m "o-1"]]]]')
	assert r == "'5000 sha2-256:10000030123456789012345678901234567890123456789012345678901234567890123 sha2-256:50000150000123456789012345678901234567890123456789012345678901234567890123 false'", 'b: ${r}'
}

fn test_c_the_native_put_bytes_a_put() {
	n := 12000
	mut ks := []cx.Node{cap: n}
	mut vs := []cx.Node{cap: n}
	for i in 0 .. n {
		ks << cx.mk_string('o-${i:05}')
		h := '${u64(i) * 0x9e3779b97f4a7c15:016x}'
		vs << cx.mk_string('sha2-256:' + h + h + h + h)
	}
	mut args := []cx.Node{len: 3}
	// warm
	args[0] = cx.mk_empty_map()
	for i in 0 .. n {
		args[1] = ks[i]
		args[2] = vs[i]
		args[0] = map_native_put(args)
	}
	gc_collect()
	args[0] = cx.mk_empty_map()
	t0 := gc_total_allocated()
	for i in 0 .. n {
		args[1] = ks[i]
		args[2] = vs[i]
		args[0] = map_native_put(args)
	}
	per := i64(gc_total_allocated() - t0) / i64(n)
	println('461 c: map_native_put allocates ${per} B a put, its argument frame reused (bar 225)')
	assert render_canonical(map_native_size([args[0]])) == '${n}'
	assert map_native_get([args[0], ks[4097]]).string_value() == vs[4097].string_value(), 'c: get'
	assert per <= 225, 'c: map_native_put allocates ${per} B a put (bar 225): the kind-qualified key is built on the heap'
	// a present put on a wide map keeps answering through the same probe
	again := map_native_put([args[0], ks[9], cx.mk_string('x')])
	assert map_native_get([again, ks[9]]).string_value() == 'x', 'c: present put'
	assert render_canonical(map_native_size([again])) == '${n}', 'c: present put size'
}
