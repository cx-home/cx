module code

// map_put_fold_owner_461_test.v — https://github.com/cx-home/cx-core-code/issues/461
// (keeper core-seat-12131515r's HOLD on the in-place reduce accumulator,
// issuecomment-7779251608): the in-place right follows the fold's
// accumulator, not the last map-put. A step whose tail put takes the
// accumulator may call a def that puts to other maps; those puts answer as
// they do outside a fold, so a map one binding holds never takes a member a
// later put gave another binding.
//   e — append: x = put(base, a), y = put(x, b) in a def the step calls;
//       x keeps len(base)+1, every step, walker fold and compiled fold
//   f — replace: x = put(base, k1, z), y = put(x, k2, w) with k1, k2 present
//       in base; x reads base's value at k2, every step, both tiers
//   g — a step that answers its accumulator unchanged on one branch (two
//       uses: no transient fold) and one that answers an outer map on one
//       branch (one use: the next step's put on that map is not in place):
//       the answers and the outer map are as before
import cx

const mfo_defs =
	'[?def keys (\$pfx \$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat \$pfx [\$string [+ 100000 \$i]]]]]]] ' +
	'[?def vals (\$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$concat "v" [\$string [* 7 \$i]]]]]]] ' +
	'[?def fold (\$m0 \$ks \$vs \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a [\$nth \$ks \$i] [\$nth \$vs \$i]]]] [init \$m0]]] ' +
	// two put chains: x from base, y from x; answers what x reads
	'[?def app2 (\$b \$i) [?let [= \$x [\$map-put \$b [\$concat "a" [\$string \$i]] 1]] [= \$y [\$map-put \$x [\$concat "b" [\$string \$i]] 2]] [\$map-size \$x]]] ' +
	'[?def rep2 (\$b \$i) [?let [= \$x [\$map-put \$b "i-100007" [\$concat "z" [\$string \$i]]]] [= \$y [\$map-put \$x "i-100008" [\$concat "w" [\$string \$i]]]] [\$map-get \$x "i-100008"]]] ' +
	'[?def capp (\$base \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a \$i [\$app2 \$base \$i]]]] [init {}]]] ' +
	'[?def crep (\$base \$n) [?reduce [?to-sequence [\$range 1 \$n]] [using [?fn (\$a \$i) [\$map-put \$a \$i [\$rep2 \$base \$i]]]] [init {}]]] '

fn mfo_eval(src string) string {
	out := eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space().trim("'")
}

// the step's answers 1..n joined by spaces, the base's size after
fn mfo_read(m string, n int) string {
	return '[\$concat [?reduce [\$range 1 ${n}] [using [?fn (\$s \$i) [\$concat \$s " " [\$string [\$map-get ${m} \$i]]]]] [init ""]] " | " [\$string [\$map-size \$base]] " " [\$map-get \$base "i-100008"]]'
}

const mfo_base = '[= \$base [\$fold {} [\$keys "i-" 100] [\$vals 100] 100]] '

fn test_e_append_follows_the_accumulator() {
	want := ' 101 101 101 101 101 | 100 v56'
	walker := mfo_eval(mfo_defs + '[?let ' + mfo_base +
		'[= \$m [?reduce [?to-sequence [\$range 1 5]] [using [?fn (\$a \$i) [\$map-put \$a \$i [\$app2 \$base \$i]]]] [init {}]]] ' +
		mfo_read('\$m', 5) + ']')
	compiled := mfo_eval(mfo_defs + '[?let ' + mfo_base + '[= \$m [\$capp \$base 5]] ' + mfo_read('\$m', 5) + ']')
	println('461 owner e: walker fold ${walker} / compiled fold ${compiled} (want ${want})')
	assert walker == want && compiled == want, 'e: x took the key only y was given: walker fold ${walker}, compiled fold ${compiled}'
}

fn test_f_replace_follows_the_accumulator() {
	want := ' v56 v56 v56 v56 v56 | 100 v56'
	walker := mfo_eval(mfo_defs + '[?let ' + mfo_base +
		'[= \$m [?reduce [?to-sequence [\$range 1 5]] [using [?fn (\$a \$i) [\$map-put \$a \$i [\$rep2 \$base \$i]]]] [init {}]]] ' +
		mfo_read('\$m', 5) + ']')
	compiled := mfo_eval(mfo_defs + '[?let ' + mfo_base + '[= \$m [\$crep \$base 5]] ' + mfo_read('\$m', 5) + ']')
	println('461 owner f: walker fold ${walker} / compiled fold ${compiled} (want ${want})')
	assert walker == want && compiled == want, 'f: x read the replacement only y was given: walker fold ${walker}, compiled fold ${compiled}'
}

fn test_g_branches_answer_as_before() {
	// the accumulator unchanged on odd steps (two uses: no transient fold)
	r := mfo_eval(mfo_defs + '[?let ' + mfo_base +
		'[= \$m [?reduce [?to-sequence [\$range 1 10]] [using [?fn (\$a \$i) [?if [= [% \$i 2] 1] [then \$a] [else [\$map-put \$a \$i \$i]]]]] [init {}]]] ' +
		'[\$concat [\$string [\$map-size \$m]] " " [\$string [\$map-get \$m 10]] " " [\$string [\$map-contains \$m 9]]]]')
	assert r == '5 10 false', 'g (unchanged branch): ${r}'
	// the outer map on step 5: step 6 puts on it, and it keeps its 100
	r2 := mfo_eval(mfo_defs + '[?let ' + mfo_base +
		'[= \$m [?reduce [?to-sequence [\$range 1 8]] [using [?fn (\$a \$i) [?if [= \$i 5] [then \$base] [else [\$map-put \$a \$i \$i]]]]] [init {}]]] ' +
		'[\$concat [\$string [\$map-size \$m]] " " [\$string [\$map-size \$base]] " " [\$string [\$map-contains \$base 6]] " " [\$string [\$map-contains \$m 4]]]]')
	assert r2 == '103 100 false false', 'g (outer map branch): ${r2}'
}
