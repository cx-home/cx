module main

import os
import testenv

// impure_def_replay_equal_test.v — https://github.com/cx-home/cx-core-code/issues/413
// (DESIGN-413 §3, issuecomment-7593983245 and its addendum issuecomment-7594061424):
// a plain impure def runs on the compiled tree under `cx run`, through the
// effect log. No effect may act twice: every arm of every shape — the walker
// (W, CX_COMPILED_DEFS=0), the default (C), native off (C0) and a bail after
// each logged call (B(k), CX_EFF_BAIL_AT=k) — must end with the same file
// bytes, stdout and exit code as the walker, no logged call unread and no
// replayed call refused (CX_EFF_STATS=1). The clock a body reads is printed
// by its caller and written to the file: the two must be one read.
// The tree asserts (a shape marked A or B runs its impure defs on the tree,
// with no bail on C) are red until DESIGN-413 step A (A rows) and step B (B rows).

struct Shape {
	name  string
	step  string // A / B: on the tree after that step (Ab / Bb: and bails by design, an err or a lazy answer);
	// O: open — DESIGN-413 has it on the tree, it reads impure_tree_runs=0 at the change (a def
	// reached only through a [?fn] value; why not read), equality still asserted; W: the walker's; F: a [?fn] body (main)
	neff  int    // the bail arms run k = 0 .. neff + 1
	what  string
	prog  string
}

const shapes = [
	Shape{
		name: 'S1'
		step: 'A'
		neff: 1
		what: 'one effect, then a pure tail'
		prog: '[?def s1 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [+ \$x 1]]]\n[\$s1 1]'
	},
	Shape{
		name: 'S2'
		step: 'A'
		neff: 2
		what: 'effect 1, pure work, effect 2, a tail (B(1) is the bail between the effects)'
		prog: '[?def s2 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'1;\']] [= \$y [* \$x 3]] [= \$b [\$io-append-file \'@P@\' [?str \'2:{\$y};\']]] [+ \$y 1]]]\n[\$s2 4]'
	},
	Shape{
		name: 'S2n'
		step: 'Ab'
		neff: 2
		what: 'S2 with the form between the effects an operand fault (err)'
		prog: '[?def s2n impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'1;\']] [= \$y [\$str-to-int \$x]] [= \$b [\$io-append-file \'@P@\' \'2;\']] [?str \'y={\$y}\']]]\n[\$s2n \'zz\']'
	},
	Shape{
		name: 'S3'
		step: 'Ab'
		neff: 4
		what: 'an effect answering an err, a later effect after it (in the caller)'
		prog: '[?def s3 impure (\$x) [?let [= \$b [\$io-append-file \'@P@\' \'1;\']] [= \$a [\$io-append-file \'/nonexistent-413/f\' \'x\']] [= \$c [\$io-append-file \'@P@\' \'3;\']] \$x]]\n[?def s3b impure (\$x) [?let [= \$r [\$s3 \$x]] [= \$c [\$io-append-file \'@P@\' \'after;\']] \'ok\']]\n[\$s3b 5]'
	},
	Shape{
		name: 'S4'
		step: 'Ab'
		neff: 4
		what: 'an effect answering a lazy iterator'
		prog: '[?def s4 impure (\$x) [?let [= \$h [\$io-open \'@Q@\' \'r\']] [= \$it [\$io-line-iter \$h]] [= \$b [\$io-append-file \'@P@\' \'n;\']] \$it]]\n[?let [= \$v [?to-array [\$s4 5]]] [\$count \$v]]'
	},
	Shape{
		name: 'S5'
		step: 'A'
		neff: 3
		what: 'an effect in each branch of ?if / ?match, chosen by an earlier effect'
		prog: '[?def s5 impure (\$x) [?let [= \$t [\$io-read-file \'@Q@\']] [= \$w [?if [= \$t \'\'] [then [\$io-append-file \'@P@\' \'empty;\']] [else [\$io-append-file \'@P@\' \'full;\']]]] [= \$m [?match \$x [case 1 [\$io-append-file \'@P@\' \'one;\']] [else [\$io-append-file \'@P@\' \'other;\']]]] \$x]]\n[\$s5 1]'
	},
	Shape{
		name: 'S6'
		step: 'A'
		neff: 3
		what: 'effect arguments built from an earlier effect (the clock)'
		prog: '[?def s6 impure (\$x) [?let [= \$c [\$time-now]] [= \$w [\$io-append-file \'@P@\' [?str \'<c>{\$c}</c>;\']]] [= \$v [\$io-append-file \'@P@\' \'after;\']] [?str \'<c>{\$c}</c>\']]]\n[\$s6 1]'
	},
	Shape{
		name: 'S7'
		step: 'B'
		neff: 5
		what: 'io forwarders by handle and a module impure def (time:now)'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?lib \'cx-stdlib/time\' as=time]\n[?def s7 impure (\$x) [?let [= \$h [\$io:open \'@P@\' \'a\']] [= \$w [\$io:write-line \$h \'fwd\']] [= \$c [\$io:close \$h]] [= \$t [\$time:now]] [= \$v [\$io:append-file \'@P@\' [?str \'<c>{\$t}</c>;\']]] [?str \'<c>{\$t}</c>\']]]\n[\$s7 1]'
	},
	Shape{
		name: 'S8'
		step: 'A'
		neff: 2
		what: '8 typed parameters'
		prog: '[?def s8 impure (\$a::string \$b::string \$c::string \$d::string \$e::string \$f::string \$g::string \$h::string) [?let [= \$w [\$io-append-file \'@P@\' [?str \'{\$a}{\$b}{\$c}{\$d};\']]] [= \$v [\$io-append-file \'@P@\' [?str \'{\$e}{\$f}{\$g}{\$h};\']]] [?str \'{\$a}{\$h}\']]]\n[\$s8 \'a\' \'b\' \'c\' \'d\' \'e\' \'f\' \'g\' \'h\']'
	},
	Shape{
		name: 'S8strict'
		step: 'W'
		neff: 2
		what: '8 typed parameters under --strict (the walker)'
		prog: '[?def s8 impure (\$a::string \$b::string \$c::string \$d::string \$e::string \$f::string \$g::string \$h::string) [?let [= \$w [\$io-append-file \'@P@\' [?str \'{\$a}{\$b}{\$c}{\$d};\']]] [= \$v [\$io-append-file \'@P@\' [?str \'{\$e}{\$f}{\$g}{\$h};\']]] [?str \'{\$a}{\$h}\']]]\n[\$s8 \'a\' \'b\' \'c\' \'d\' \'e\' \'f\' \'g\' \'h\']'
	},
	Shape{
		name: 'N1'
		step: 'B'
		neff: 4
		what: 'impure calls impure, an effect in each'
		prog: '[?def leaf impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'L{\$x};\']]] [= \$b [\$io-append-file \'@P@\' \'L2;\']] [* \$x 2]]]\n[?def top impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'T1;\']] [= \$y [\$leaf \$x]] [= \$b [\$io-append-file \'@P@\' \'T2;\']] [+ \$y 1]]]\n[\$top 3]'
	},
	Shape{
		name: 'N2'
		step: 'Bb'
		neff: 4
		what: 'the callee is a command; its effect outside its [effects] (CXER0271) and inside'
		prog: '[?def cmdw impure [effects [write]] (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'C{\$x};\']]] \$x]]\n[?def cmdr impure [effects [read]] (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'R;\']] \$x]]\n[?def top impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'T1;\']] [= \$y [\$cmdw \$x]] [= \$z [\$cmdr \$x]] [= \$b [\$io-append-file \'@P@\' \'T2;\']] [?str \'{\$y} {\$z}\']]]\n[\$top 3]'
	},
	Shape{
		name: 'N3'
		step: 'B'
		neff: 4
		what: 'the callee is idempotent, called twice with one key'
		prog: '[?def once impure [idempotent] (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'I{\$x};\']]] [* \$x 10]]]\n[?def top impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'T1;\']] [= \$y [\$once \$x]] [= \$z [\$once \$x]] [= \$b [\$io-append-file \'@P@\' \'T2;\']] [+ \$y \$z]]]\n[\$top 3]'
	},
	Shape{
		name: 'N4'
		step: 'B'
		neff: 4
		what: 'the callee has a defaulted parameter (a binding the tree does not take: B2)'
		prog: '[?def dflt impure (\$x \$y=7) [?let [= \$a [\$io-append-file \'@P@\' [?str \'D{\$x}{\$y};\']]] [+ \$x \$y]]]\n[?def top impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'T1;\']] [= \$y [\$dflt \$x]] [= \$z [\$dflt [+ \$x 1]]] [= \$b [\$io-append-file \'@P@\' \'T2;\']] [+ \$y \$z]]]\n[\$top 3]'
	},
	Shape{
		name: 'N4n'
		step: 'B'
		neff: 4
		what: 'a labelled call of a def (P3: its caller on the tree, the callee\'s binding the walker\'s)'
		prog: '[?def dflt impure (\$x \$y=7) [?let [= \$a [\$io-append-file \'@P@\' [?str \'D{\$x}{\$y};\']]] [+ \$x \$y]]]\n[?def top impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'T1;\']] [= \$y [\$dflt \$x]] [= \$z [\$dflt \$x y=1]] [= \$b [\$io-append-file \'@P@\' \'T2;\']] [+ \$y \$z]]]\n[\$top 3]'
	},
	Shape{
		name: 'D'
		step: 'W'
		neff: 2
		what: 'a body ending in [?do] whose second form answers an err'
		prog: '[?def d1 impure (\$x) [?do [\$io-append-file \'@P@\' \'e1;\'] [/ \$x 0] [\$io-append-file \'@P@\' \'e2;\']]]\n[?let [= \$r [\$d1 1]] \'done\']'
	},
	Shape{
		name: 'L'
		step: 'A'
		neff: 3
		what: 'a [?fn] literal passed to an effect call and to an impure callee'
		prog: '[?def app impure (\$f \$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'A{[\$f \$x]};\']]] [\$f \$x]]]\n[?def l1 impure (\$x) [?let [= \$f [?fn (\$y) [+ \$y 1]]] [= \$a [\$io-append-file \'@P@\' [?str \'L{[\$f \$x]};\']]] [= \$r [\$app \$f \$x]] [= \$b [\$io-append-file \'@P@\' \'L2;\']] \$r]]\n[\$l1 1]'
	},
	Shape{
		name: 'R'
		step: 'A'
		neff: 4
		what: 'the def called from a pure def [?fn] inside a compiled run, and from a [par] map (cx-core-code#176) — the [?fn]\'s tail call of the def is an ordinary call since the walker stopped looping into a def with a tree (tco_tree_takes, https://github.com/cx-home/cx-core-code/issues/413), so the def runs on the tree, its effect logged; on c4d1b9abe the walker\'s trampoline ran its body (impure_tree_runs=0)'
		prog: '[?def eff impure (\$x) [?let [= \$w [\$io-append-file \'@P@\' \'q\']] \$x]]\n[?def f (\$g \$d) [?let [= \$a [?to-array [?map (1, 2, 3) [using [?fn (\$x) [\$g \$x]]] [par]]]] [+ [\$count \$a] [/ 6 \$d]]]]\n[?def h (\$g) [?let [= \$v [\$g 5]] [/ \$v 0]]]\n([\$f [?fn (\$x) [\$eff \$x]] 0], [\$h [?fn (\$x) [\$eff \$x]]])'
	},
	Shape{
		name: 'T'
		step: 'A'
		neff: 1000
		what: 'a self-tail-recursive impure def making 1,000 effects (the log bound)'
		prog: '[?def t impure (\$n \$acc) [?if [= \$n 0] [then \$acc] [else [?let [= \$a [\$io-append-file \'@P@\' \'x\']] [\$t [- \$n 1] [+ \$acc 1]]]]]]\n[\$t 1000 0]'
	},
	Shape{
		name: 'X'
		step: 'A'
		neff: 4
		what: 'a [?reduce] step [?fn] calling the impure def'
		prog: '[?def leaf impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'X{\$i};\']]] \$i]]\n[?def x1 impure (\$n) [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i) [+ \$acc [\$leaf \$i]]]] [init 0]]]\n[\$x1 4]'
	},
	// https://github.com/cx-home/cx-core-code/issues/432: red on core main 976c95983 —
	// the default arm (native on) answered CXER0001 with the file empty. The step
	// [?fn] handed to a PURE def is run by that def's walker fallback under the
	// run's guard: its first write is refused before it acts and the refusal is
	// noted. The run went on and acted (and logged) \$io:close; it bailed only at
	// its end, and the re-run met the close entry at the first write. DESIGN-432
	// Rule N: an effectful run makes no call after a refusal was noted in it.
	// FWL calls the step once, with no fold.
	Shape{
		name: 'FWS'
		step: 'F'
		neff: 7
		what: 'a step [?fn] handed to another def\'s [?reduce] writes each line through an io handle verb'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def fw2 impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$end [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [?let [= \$c [\$io:close \$out]] \$end.n]]]\n[\$fw2 \'@P@\' 5]'
	},
	// https://github.com/cx-home/cx-core-code/issues/432 DESIGN-432 S1
	// (issuecomment-7670456445): two more ways a refusal is noted inside an
	// effectful run that goes on to act — a step held in a map value the pure
	// def calls once (FWP), and the refused call an impure def with a later
	// logged call after the pure def's (FWN). On core main 976c95983: FWP's
	// default arm (native on) and B2..B4 answer CXER0001 with the file empty
	// (refused=1); FWN is equal on every arm and stays as a guard row. The
	// third shape of that slice, FWM (the step run by a [?map] in the pure
	// def), has a second cause and is https://github.com/cx-home/cx-core-code/issues/433's
	// first row (JUDGE (4), issuecomment-7673360551)
	Shape{
		name: 'FWP'
		step: 'F'
		neff: 3
		what: 'a step held in a map value: the pure def reads it from the map and calls it once (no fold); it writes through an io handle verb\'s forwarder'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def callm (\$m \$x) [?let [= \$f \$m.f] {r: [\$f null \$x], k: 1}]]\n[?def fwp impure (\$path) [?let [= \$out [\$io:open \$path "w"]] [= \$end [\$callm {f: [?fn (\$_ \$line) [\$io:write-string \$out \$line]]} \'L1;\']] [?let [= \$c [\$io:close \$out]] \$end.k]]]\n[\$fwp \'@P@\']'
	},
	Shape{
		name: 'FWN'
		step: 'F'
		neff: 4
		what: 'the refused call an impure def ([?fn] value calling \$leaf in the pure def), a logged \$io-append-file after the pure def\'s call'
		prog: '[?def leaf impure (\$p \$i) [?let [= \$a [\$io-append-file \$p [?str \'X{\$i};\']]] \$i]]\n[?def call1 (\$step \$x) {r: [\$step \$x], k: 1}]\n[?def fwn impure (\$p) [?let [= \$z [\$io-append-file \$p \'A;\']] [= \$end [\$call1 [?fn (\$i) [\$leaf \$p \$i]] 7]] [?let [= \$c [\$io-append-file \$p \'Z;\']] \$end.k]]]\n[\$fwn \'@P@\']'
	},
	Shape{
		name: 'FWL'
		step: 'F'
		neff: 5
		what: 'a step [?fn] handed to a pure def that calls it once, no fold'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def call1 (\$step \$x) {r: [\$step null \$x], k: 1}]\n[?def fwl impure (\$path) [?let [= \$out [\$io:open \$path "w"]] [= \$end [\$call1 [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \'L1;\']] [?let [= \$c [\$io:close \$out]] \$end.k]]]\n[\$fwl \'@P@\']'
	},
	// https://github.com/cx-home/cx-core-code/issues/433 DESIGN-433 S1
	// (issuecomment-7673798652): an effect made under a guard lift that logs
	// nothing, inside an effectful run. A pure def's comprehension is handed to
	// the interpreter with the run's guard lifted (fcomp_eval); a step [?fn]
	// handed in as a value is no call head the comprehension's check can see,
	// so its writes acted in the run unlogged. FWM: the map alone — on Rule N's
	// fix arm B2 answered CXER0001 (the re-run met the close entry at the first
	// write). FWMS: the map, then FWS's fold — the fold's refused write bails
	// the run with the log holding the open alone and the re-run made the
	// map's writes a second time: 27 bytes for 18, exit 0, at default settings.
	// FWMN: the step called by a pure def with no comprehension (three direct
	// calls). FWMH: an already-open line reader handed to the pure def and
	// pulled inside its comprehension, then FWS's fold. Rule G: while an
	// effectful run is open the guard is lifted only by that run's logged
	// effect points
	Shape{
		name: 'FWM'
		step: 'F'
		neff: 7
		what: 'FWS with the step run by [?map … [using \$step]] in the pure def, its answer counted'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def each2 (\$step \$n) [\$count [?map [\$range 1 \$n] [using [?fn (\$i) [\$step null [?str \'L{\$i};\']]]]]]]\n[?def fwm impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$end [\$each2 [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [?let [= \$c [\$io:close \$out]] \$end]]]\n[\$fwm \'@P@\' 5]'
	},
	Shape{
		name: 'FWMS'
		step: 'F'
		neff: 8
		what: 'FWM\'s map, then FWS\'s fold, in one impure def'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def each2 (\$step \$n) [\$count [?map [\$range 1 \$n] [using [?fn (\$i) [\$step null [?str \'M{\$i};\']]]]]]]\n[?def fw5 impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$m [\$each2 [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [= \$end [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [?let [= \$c [\$io:close \$out]] [?str \'{\$m}/{\$end.n}\']]]]\n[\$fw5 \'@P@\' 3]'
	},
	Shape{
		name: 'FWMN'
		step: 'F'
		neff: 8
		what: 'the step called three times by a pure def with no comprehension, then FWS\'s fold'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def call3 (\$step \$a) [?let [= \$x [\$step null \'N1;\']] [= \$y [\$step null \'N2;\']] [= \$z [\$step null \'N3;\']] [+ \$a 3]]]\n[?def fw6 impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$m [\$call3 [?fn (\$_ \$line) [\$io:write-string \$out \$line]] 0]] [= \$end [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [?let [= \$c [\$io:close \$out]] [?str \'{\$m}/{\$end.n}\']]]]\n[\$fw6 \'@P@\' 3]'
	},
	Shape{
		name: 'FWMH'
		step: 'F'
		neff: 6
		what: 'an open line reader handed to a pure def and pulled inside its [?map], then FWS\'s fold'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def pull2 (\$it) [\$count [?map \$it [using [?fn (\$l) [?str \'{\$l}!\']]]]]]\n[?def fw7 impure (\$path \$n) [?let [= \$h [\$io-open \'@Q@\' \'r\']] [= \$out [\$io:open \$path "w"]] [= \$m [\$pull2 [\$io-line-iter \$h]]] [= \$end [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]] [?let [= \$c [\$io:close \$out]] [= \$c2 [\$io-close \$h]] [?str \'{\$m}/{\$end.n}\']]]]\n[\$fw7 \'@P@\' 3]'
	},
	// https://github.com/cx-home/cx-core-code/issues/432 JUDGE-432 (5)
	// (issuecomment-7673712914), slice S8: a region's CLOSE is an acting point
	// too. FWS's fold as the body of each region form exec_region handles: the
	// pure callee's walker fallback refuses the step's write and notes it, the
	// body answers, and on 401871e69 the region was logged CLOSED with that
	// answer (a circuit-breaker's success counted) — the walker's re-run then
	// answered the region from the CLOSED entry without running its body: the
	// file empty, exit 0, the right answer, refused=0 (box-p
	// measure/core-seat-12130705/fwg/red-401871e69.txt). Rule N at the close:
	// the run bails before the exit action, the region stays OPEN in the log
	// and the re-run walks its body once
	Shape{
		name: 'FWGT'
		step: 'F'
		neff: 7
		what: 'FWS with the fold as the body of a [?timeout 5s] region: the refusal is noted inside the region, the region\'s close is the next acting point'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def fwgt impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$end [?timeout 5s [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]]] [?let [= \$c [\$io:close \$out]] \$end.n]]]\n[\$fwgt \'@P@\' 5]'
	},
	Shape{
		name: 'FWGR'
		step: 'F'
		neff: 7
		what: 'FWS with the fold as the body of a [?retry max=3] region whose attempt 1 answers'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def fwgr impure (\$path \$n) [?let [= \$out [\$io:open \$path "w"]] [= \$end [?retry max=3 delay=10ms backoff=exponential jitter=none [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]]] [?let [= \$c [\$io:close \$out]] \$end.n]]]\n[\$fwgr \'@P@\' 5]'
	},
	Shape{
		name: 'FWGL'
		step: 'F'
		neff: 13
		what: 'the fold as the body of a [?rate-limit max=2] region over 3 calls (append): 2 admitted, the third CXER0151 — a token spent twice admits one'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def fwgl impure (\$path \$n) [?let [= \$out [\$io:open \$path "a"]] [= \$end [?rate-limit name=\'fwgl\' max=2 per=60s [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n]]] [?let [= \$c [\$io:close \$out]] \$end]]]\n[?def k impure (\$i) [?match [\$fwgl \'@P@\' \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 2]} {[\$k 3]} {[\$k 4]}\']'
	},
	Shape{
		name: 'FWGC'
		step: 'F'
		neff: 9
		what: 'the fold as the body of a [?circuit-breaker threshold=0.6 min-samples=3] region, then err bodies under the same breaker: ok, err, err, then CXER0150 at call 4 — the first call\'s success counted once (twice: call 4 runs; never: call 4 runs)'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fold2 (\$acc \$step \$n) [?reduce [\$range 1 \$n] [using [?fn (\$state \$i) {acc: [\$step \$state.acc [?str \'L{\$i};\']], n: \$i}]] [init {acc: \$acc, n: 0}]]]\n[?def fwgc impure (\$path \$i) [?if [= \$i 1] [then [?let [= \$out [\$io:open \$path "w"]] [= \$end [?circuit-breaker threshold=0.6 window=60s reset=30s min-samples=3 name=\'fwgc\' [\$fold2 null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] 5]]] [?let [= \$c [\$io:close \$out]] \$end.n]]] [else [?circuit-breaker threshold=0.6 window=60s reset=30s min-samples=3 name=\'fwgc\' [/ \$i 0]]]]]\n[?def k impure (\$i) [?match [\$fwgc \'@P@\' \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]} {[\$k 4]} {[\$k 5]}\']'
	},
	Shape{
		name: 'F'
		step: 'F'
		neff: 4
		what: 'a [?reduce] step [?fn] making a call_e (the effectful [?fn] path on main)'
		prog: '[?def f1 impure (\$n) [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i) [?let [= \$w [\$io-append-file \'@P@\' [?str \'F{\$i};\']]] [+ \$acc \$i]]]] [init 0]]]\n[\$f1 4]'
	},
	Shape{
		name: 'F2'
		step: 'F'
		neff: 9
		what: 'a [?reduce] step calling a [?fn] value that makes a call_e (exec_call_l_eff)'
		prog: '[?def f2 impure (\$n) [?let [= \$g [?fn (\$i) [?let [= \$w [\$io-append-file \'@P@\' [?str \'G{\$i};\']]] \$i]]] [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i) [?let [= \$u [\$io-append-file \'@P@\' [?str \'S{\$i};\']]] [= \$v [\$g \$i]] [= \$z [\$io-append-file \'@P@\' \'Z;\']] [+ \$acc \$v]]]] [init 0]]]]\n[\$f2 3]'
	},
	Shape{
		name: 'I'
		step: 'Ab'
		neff: 3
		what: 'an effect call given a lazy iterator over a file (rule 6b)'
		prog: '[?def i1 impure (\$x) [?let [= \$h [\$io-open \'@Q@\' \'r\']] [= \$w [\$io-append-file \'@P@\' [\$io-line-iter \$h]]] [= \$c [\$io-close \$h]] [= \$v [\$io-append-file \'@P@\' \'after;\']] \$x]]\n[\$i1 1]'
	},
	Shape{
		name: 'NG'
		step: 'Ab'
		neff: 5
		what: 'a NaN argument to a logged call (design-core413b 15:05: refused on the re-run, every later call acted again)'
		prog: '[?def na impure (\$n) [?let [= \$a [\$io-append-file \'@P@\' \'1;\']] [= \$d [\$random-choose \$n]] [= \$b [\$io-append-file \'@P@\' \'2;\']] [= \$e [\$io-append-file \'/nonexistent-413/f\' \'x\']] [= \$c [\$io-append-file \'@P@\' \'3;\']] [?str \'d={\$d}\']]]\n[\$na ([\$sqrt -1], [\$sqrt -1])]'
	},
	Shape{
		name: 'NF'
		step: 'Bb'
		neff: 6
		what: 'a NaN argument to a command callee inside the run'
		prog: '[?def cmd impure [effects [write]] (\$v) [?let [= \$a [\$io-append-file \'@P@\' [?str \'C{\$v};\']]] 1]]\n[?def na impure (\$n) [?let [= \$a [\$io-append-file \'@P@\' \'1;\']] [= \$d [\$cmd \$n]] [= \$b [\$io-append-file \'@P@\' \'2;\']] [= \$e [\$io-append-file \'/nonexistent-413/f\' \'x\']] [= \$c [\$io-append-file \'@P@\' \'3;\']] [?str \'d={\$d}\']]]\n[\$na [\$sqrt -1]]'
	},
	Shape{
		name: 'FN'
		step: 'F'
		neff: 10
		what: 'a NaN argument in a [?reduce] step [?fn] (main answered CXER0001 where the walker answers CXER3401)'
		prog: '[?def f1 impure (\$q) [?reduce (1, 2) [using [?fn (\$acc \$i) [?let [= \$a [\$io-append-file \'@P@\' \'1;\']] [= \$d [\$random-choose \$q]] [= \$b [\$io-append-file \'@P@\' \'2;\']] [= \$e [\$io-append-file \'/nonexistent-413/f\' \'x\']] [= \$c [\$io-append-file \'@P@\' \'3;\']] [+ \$acc \$i]]]] [init 0]]]\n[\$f1 ([\$sqrt -1], [\$sqrt -1])]'
	},
	Shape{
		name: 'Q3'
		step: 'A'
		neff: 3
		what: 'three effects with distinct marks (the forced-refusal row reads it)'
		prog: '[?def q3 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$b [\$io-append-file \'@P@\' \'b;\']] [= \$c [\$io-append-file \'@P@\' \'c;\']] \$x]]\n[\$q3 1]'
	},
	Shape{
		name: 'FR'
		step: 'A'
		neff: 6
		what: 'a [?for] calling a two-effect impure def'
		prog: '[?def two impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$i};\']]] \$i]]\n[?def fr impure (\$n) [?to-array [?for [in \$i [\$range 1 \$n]] [yield [\$two \$i]]]]]\n[\$fr 3]'
	},
	Shape{
		name: 'WS'
		step: 'W'
		neff: 3
		what: 'a non-tail self call: the walker scrubs each level (walk_let_scrub, walker_let_scrub_memory_test)'
		prog: '[?def ws impure (\$n) [?if [= \$n 0] [then 0] [else [?let [= \$r [\$ws [- \$n 1]]] [= \$a [\$io-append-file \'@P@\' [?str \'w{\$n};\']]] [+ \$r 1]]]]]\n[\$ws 3]'
	},
	Shape{
		name: 'WJ'
		step: 'W'
		neff: 2
		what: 'a write of joined chunks: the walker fuses it in place (walker_write_join_own_test)'
		prog: '[?lib "cx-stdlib/strings" as=str] [?lib "cx-stdlib/io" as=io]\n[?def wj impure (\$out \$s) [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks \$s 2] ","]]] [= \$v [\$io:write-string \$out "|"]] 1]]\n[?let [= \$out [\$io:open \'@P@\' "w"]] [= \$v [\$wj \$out "abcdef"]] [= \$c [\$io:close \$out]] \$v]'
	},
	// https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7602729900 (the
	// revert of steps 0+A+B+C): an impure def calling another impure def more
	// than once, the callee calling a closure value — the walker's re-run of
	// a bail refused the first call (CXER0001) where the run had made it
	Shape{
		name: 'NN'
		step: 'Bb'
		neff: 6
		what: 'an impure def calling an impure def three times, the callee calling a closure value'
		prog: '[?def ns impure (\$f) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$r [\$f]] [= \$b [\$io-append-file \'@P@\' \'b;\']] \$r]]\n[?def least impure (\$f) [\$min ([\$ns \$f], [\$ns \$f], [\$ns \$f])]]\n[?let [= \$xs [?to-sequence [?for [in \$i [\$range 1 400]] [yield [\$i, 1]]]]] [\$least [?fn () [\$count [\$distinct \$xs]]]]]'
	},
	Shape{
		name: 'NC'
		step: 'Bb'
		neff: 6
		what: 'NN with the clock read by the callee (the issue comment\'s repro, its effects written)'
		prog: '[?lib \'cx-stdlib/prof\' as=prof]\n[?def ns impure (\$f) [?let [= \$t0 [\$prof:now-cpu-ns]] [= \$_r [\$f]] [= \$t1 [\$prof:now-cpu-ns]] [= \$w [\$io-append-file \'@P@\' \'n;\']] [>= \$t1 \$t0]]]\n[?def least impure (\$f) [\$count ([\$ns \$f], [\$ns \$f], [\$ns \$f])]]\n[?let [= \$xs [?to-sequence [?for [in \$i [\$range 1 4000]] [yield [\$i, 1]]]]] [\$least [?fn () [\$count [\$distinct \$xs]]]]]'
	},
	// env:stack inside nested impure defs (env.cxd env-core186): the run's call
	// of an impure def is a frame of the stack, as the walker's is
	Shape{
		name: 'NS'
		step: 'B'
		neff: 2
		what: 'env:stack read two impure defs deep, an effect at each level'
		prog: '[?lib \'cx-stdlib/env\' as=env]\n[?def inner impure () [?let [= \$a [\$io-append-file \'@P@\' \'i;\']] [\$env:stack]]]\n[?def outer impure () [?let [= \$s [\$inner]] [= \$b [\$io-append-file \'@P@\' \'o;\']] \$s]]\n[?let [= \$s [\$outer]] ([\$count \$s], [\$first \$s]@fn, [\$first \$s]@pos, [\$nth \$s 2]@fn, [\$nth \$s 2]@pos)]'
	},
	Shape{
		name: 'NS3'
		step: 'B'
		neff: 3
		what: 'env:stack three defs deep: two on the tree, the innermost a command (the walker\'s entry, B2)'
		prog: '[?lib \'cx-stdlib/env\' as=env]\n[?def inner impure [effects [write]] (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'i;\']] [\$env:stack]]]\n[?def mid impure () [?let [= \$s [\$inner 1]] [= \$b [\$io-append-file \'@P@\' \'m;\']] \$s]]\n[?def outer impure () [?let [= \$s [\$mid]] [= \$c [\$io-append-file \'@P@\' \'o;\']] \$s]]\n[?let [= \$s [\$outer]] ([\$count \$s], [?str \'{[\$first \$s]@fn}@{[\$first \$s]@pos} {[\$nth \$s 2]@fn}@{[\$nth \$s 2]@pos} {[\$nth \$s 3]@fn}@{[\$nth \$s 3]@pos}\'])]'
	},
	Shape{
		name: 'EL'
		step: 'A'
		neff: 2
		what: 'P3: an element literal with a name expression ([?element]) and attribute holes reading a parameter'
		prog: '[?def el impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "r" [?attr "k" \$x] [?attr "n" 1]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k};\']]] \$e]]\n[\$el 3]'
	},
	Shape{
		name: 'EL2'
		step: 'A'
		neff: 2
		what: 'P3: an element literal whose attribute and child read a parameter (a wlit on the impure tree)'
		prog: '[?def el2 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=\$x [s \$x]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k};\']]] \$e]]\n[\$el2 3]'
	},
	Shape{
		name: 'EL3'
		step: 'O'
		neff: 2
		what: 'P3: an element literal whose holes call a program def and a pure builtin, an empty [?element] child (open: a program def is not in the compile\'s scope table, so the hole keeps the walker; a module sibling\'s is taken)'
		prog: '[?def pd pure (\$y) [* \$y 2]]\n[?def el3 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "r" [?attr "k" [\$pd \$x]] [?attr "s" [\$string-length "abc"]] [?element "g"]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k};\']]] \$e]]\n[\$el3 3]'
	},
	Shape{
		name: 'ELI'
		step: 'A'
		neff: 3
		what: 'P3/P5: an [?element] whose attribute calls an impure def (P5: the tree\'s constructor arm, the call made and logged; its effect acts once on every arm)'
		prog: '[?def ie impure (\$y) [?let [= \$w [\$io-append-file \'@P@\' \'h;\']] \$y]]\n[?def eli impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "r" [?attr "k" [\$ie \$x]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k};\']]] \$e]]\n[\$eli 3]'
	},
	Shape{
		name: 'EK'
		step: 'A'
		neff: 5
		what: 'P5: an [?element] built by the tree — a computed name, attributes and children reading parameters, impure def calls in an attribute, a child and a later attribute (logged in written order), a nested [?element], a [?splice] of a sequence'
		prog: '[?def ie impure (\$y) [?let [= \$w [\$io-append-file \'@P@\' [?str \'h{\$y};\']]] \$y]]\n[?def ek impure (\$x \$xs) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element [?str \'r{\$x}\'] [?attr "k" [\$ie \$x]] [?attr "n" 1] [?element "s" \$x] [?splice \$xs] [\$ie \'c\'] [?attr "z" [\$ie \'z\']]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k}{\$e@z}{\$e@n};\']]] \$e]]\n[\$ek 3 ([i 1], [i 2])]'
	},
	Shape{
		name: 'EKA'
		step: 'A'
		neff: 2
		what: 'P5: an [?element] whose name is absent — absent itself, its attribute\'s impure call never made; an absent attribute name skips its value\'s call'
		prog: '[?def ie impure (\$y) [?let [= \$w [\$io-append-file \'@P@\' [?str \'h{\$y};\']]] \$y]]\n[?def eka impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element [?if [= \$x 0] [then ()] [else "r"]] [?attr "k" [\$ie \$x]]]] [= \$f [?element "q" [?attr [?if [= \$x 0] [then ()] [else "k"]] [\$ie \'v\']] [?attr "m" \$x]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$count \$e]}{[\$name \$f]}{\$f@m};\']]] \$f]]\n[\$eka 0]'
	},
	Shape{
		name: 'EKE'
		step: 'Ab'
		neff: 3
		what: 'P5: an [?element] whose child answers an err after an impure call in it (the walker propagates the err: the tree bails, the call replayed)'
		prog: '[?def ie impure (\$y) [?let [= \$w [\$io-append-file \'@P@\' [?str \'h{\$y};\']]] \$y]]\n[?def eke impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "r" [\$ie \$x] [/ \$x 0]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$kind-of \$e]};\']]] [\$kind-of \$e]]]\n[\$eke 3]'
	},
	Shape{
		name: 'AU'
		step: 'A'
		neff: 2
		what: 'P5: the lane\'s audit literal (c--bus-lane-go\'s tail, design-core413d 13:16): [?element "audit"] of seven [?attr] of paths, one [?attr] whose value is a module member\'s call (time:format-rfc3339), one [?splice] of a wildcard path'
		prog: '[?lib \'cx-stdlib/time\' as=time]\n[?def au impure (\$hit \$now) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "audit" [?attr "module" \$hit@module] [?attr "action" \$hit@action] [?attr "actor" \$hit@actor] [?attr "authority" \$hit@authority] [?attr "subject" \$hit@subject] [?attr "decision" \$hit@decision] [?attr "seq" \$hit@seq] [?attr "at" [\$time:format-rfc3339 \$now]] [?splice \$hit/*]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@module}{\$e@at};\']]] \$e]]\n[\$au [audit module=m action=x actor=u authority=z subject=s decision=allow seq=7 [d 1] [d 2]] [\$time:parse-rfc3339 "2026-12-11T10:00:00Z"]]'
	},
	Shape{
		name: 'NA'
		step: 'A'
		neff: 3
		what: 'P5: [\$name X] on the tree — X an impure def call\'s answer, a [\$first] of a sequence parameter (the lane\'s slot check)'
		prog: '[?def ie impure (\$y) [?let [= \$w [\$io-append-file \'@P@\' \'h;\']] \$y]]\n[?def na impure (\$x \$xs) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [?element "r" [?attr "k" \$x]]] [= \$n [\$name [\$ie \$e]]] [= \$m [\$name [\$first \$xs]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$n}{\$m};\']]] [\$concat \$n \$m]]]\n[\$na 3 ([s 1], [t 2])]'
	},
	Shape{
		name: 'FH'
		step: 'A'
		neff: 2
		what: 'P5: a [?for] in an effect-free walker hole (an element literal\'s [?splice]; a binder spelled as the def\'s parameter)'
		prog: '[?def fh impure (\$x \$xs) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=\$x [?splice [?to-sequence [?for [in \$s \$xs] [where [not [= [\$name \$s] "t"]]] [yield \$s]]]] [?splice [?to-sequence [?for [in \$x \$xs] [yield [n [\$name \$x]]]]]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$e@k}{[\$count \$e/*]};\']]] \$e]]\n[\$fh 3 ([s 1], [t 2], [u 3])]'
	},
	Shape{
		name: 'FHX'
		step: 'W'
		neff: 2
		what: 'P5: an effect directive ([?test-counter]) inside a [?for] in an element literal\'s hole keeps the walker (issuecomment-7630909501: a hole is unlogged, a bail after it would count twice)'
		prog: '[?def fhx impure (\$xs) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=1 [?splice [?to-sequence [?for [in \$s \$xs] [yield [c [?test-counter name=k op=inc]]]]]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$count \$e/*]};\']]] \$e]]\n[\$fhx ([s 1], [t 2])]'
	},
	Shape{
		name: 'FHN'
		step: 'W'
		neff: 2
		what: 'P5: an effect directive in an [?element] NAME EXPRESSION inside a [?for] in an element literal\'s hole keeps the walker (design-core413e 15:02 G1)'
		prog: '[?def fhn impure (\$xs) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=1 [?splice [?to-sequence [?for [in \$s \$xs] [yield [?element [?str "e{[?test-counter name=fn op=inc]}"] 1]]]]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$count \$e/*]};\']]] \$e]]\n[\$fhn ([s 1], [t 2])]'
	},
	Shape{
		name: 'FHP'
		step: 'W'
		neff: 2
		what: 'P5: an effect directive in a COMPUTED PATH STEP (\$m.[?test-counter …]) inside a [?for] in an element literal\'s hole keeps the walker (design-core413e 15:02 G2)'
		prog: '[?def fhp impure (\$xs \$m) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=1 [?splice [?to-sequence [?for [in \$s \$xs] [yield [c \$m.[?test-counter name=fp op=inc]]]]]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$count \$e/*]};\']]] \$e]]\n[\$fhp ([s 1], [t 2]) {1: \'a\', 2: \'b\', 3: \'c\', 4: \'d\'}]'
	},
	Shape{
		name: 'NM'
		step: 'A'
		neff: 2
		what: 'P3: core builtins the compile did not resolve (\$name, \$exists present and absent) and a wildcard child path'
		prog: '[?def nm impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=\$x [s 1] [t 2]]] [= \$n [\$name \$e]] [= \$h [\$exists \$e@k]] [= \$g [\$exists \$e@zz]] [= \$c [\$count \$e/*]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$n}{\$h}{\$g}{\$c};\']]] \$c]]\n[\$nm 3]'
	},
	Shape{
		name: 'LM'
		step: 'A'
		neff: 2
		what: 'P3: a labelled call of a module member (fp:pure tag=)'
		prog: '[?lib \'cx-stdlib/fp\' as=fp]\n[?def lm impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$r [\$fp:pure \$x tag=:sequence]] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$count \$r]};\']]] \$r]]\n[\$lm 3]'
	},
	Shape{
		name: 'TS'
		step: 'A'
		neff: 2
		what: 'P3: [?to-sequence] of a wildcard path and of an effect\'s answer, read by \$count / \$name'
		prog: '[?def ts impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$e [r k=\$x [s 1] [t 2]]] [= \$s [?to-sequence \$e/*]] [= \$n [\$name [\$first \$s]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$n}{[\$count \$s]};\']]] [\$count \$s]]]\n[\$ts 3]'
	},
	Shape{
		name: 'NE'
		step: 'A'
		neff: 3
		what: 'P3: a core builtin over an effect\'s answer ([\$name [\$io-append-file …]]): the argument made and logged on the tree, the builtin the walker\'s'
		prog: '[?def ne impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$n [\$string-length [\$string [\$exists [\$io-append-file \'@P@\' \'n;\']]]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$n};\']]] \$n]]\n[\$ne 3]'
	},
	Shape{
		name: 'MP'
		step: 'A'
		neff: 3
		what: 'P3: a map literal whose values are a parameter and an effect\'s answer, and an empty map'
		prog: '[?def mp impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$m {k: \$x, r: [\$io-read-file \'@Q@\']}] [= \$z {}] [= \$b [\$io-append-file \'@P@\' [?str \'b{[\$map-get \$m "k"]}{[\$count [\$map-keys \$z]]};\']]] [\$map-get \$m "k"]]]\n[\$mp 3]'
	},
	Shape{
		name: 'FWR'
		step: 'Ab'
		neff: 2
		what: 'a module forwarder (\$io:read-file, typed parameter) raises after an effect: the run logs it as a def call, the re-run answers that raise (cli_umbrella test_1552)'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def fwr impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [\$io:read-file \'/nonexistent-413/f\']]]\n[\$fwr 1]'
	},
	Shape{
		name: 'FWT'
		step: 'Ab'
		neff: 2
		what: 'a module forwarder (\$test:assert-equal) answers a failed assertion after an effect (cli_umbrella test_1552)'
		prog: '[?lib \'cx-stdlib/test\' as=test]\n[?def fwt impure (\$a \$b) [?let [= \$w [\$io-append-file \'@P@\' \'a;\']] [\$test:assert-equal \$a \$b]]]\n[\$fwt \'x\' \'y\']'
	},
	// a command's body stays the walker's; its tail call of an impure def
	// with a tree ran that def's body on the walker's trampoline (the
	// connector's `run` -> c--bus-lane -> c--bus-lane-go; red on core main c4d1b9abe)
	Shape{
		name: 'CT'
		step: 'A'
		neff: 2
		what: 'a command\'s tail call of an impure def (the def on the tree, not the walker\'s trampoline)'
		prog: '[?def ln impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$x};\']]] [+ \$x 1]]]\n[?def ct impure [effects [write]] (\$x) [?let [= \$y [* \$x 2]] [\$ln \$y]]]\n[\$ct 3]'
	},
	Shape{
		name: 'CT2'
		step: 'A'
		neff: 3
		what: 'a command\'s tail call of an impure def whose own tail call is another impure def'
		prog: '[?def m2 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'m2a{\$x};\']]] [= \$b [\$io-append-file \'@P@\' \'m2b;\']] \$x]]\n[?def m1 impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'m1;\']] [\$m2 [+ \$x 1]]]]\n[?def ct2 impure [effects [write]] (\$x) [\$m1 \$x]]\n[\$ct2 5]'
	},
	Shape{
		name: 'CTE'
		step: 'Ab'
		neff: 2
		what: 'a command\'s tail call of an impure def that answers an effect\'s err after an effect'
		prog: '[?def le impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [\$io-append-file \'/nonexistent-413/f\' \'x\']]]\n[?def cte impure [effects [write]] (\$x) [\$le \$x]]\n[\$cte 1]'
	},
	// a descendant step on a bound value (the connector's c--bus-lane:
	// `[?to-sequence $intent//call]`) — a walker hole, not the walker for the def
	Shape{
		name: 'DS'
		step: 'A'
		neff: 2
		what: 'a descendant step (\$e//call, \$e//*) on a parameter, counted between two effects'
		prog: '[?def ds impure (\$e) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [= \$n [\$count [?to-sequence \$e//call]]] [= \$w [\$count [?to-sequence \$e//*]]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$n}{\$w};\']]] \$n]]\n[\$ds [r [call k=1] [s [call k=2] [t]]]]'
	},
	Shape{
		name: 'CTD'
		step: 'O'
		neff: 1
		what: 'a mutual tail recursion 30000 deep through a walked def and defs with a tree, past compiled_tail_depth'
		prog: '[?def wa (\$n) [?if [= \$n 0] [then \'done\'] [else [?let [= \$s [?to-sequence [?for [in \$k [\$range 1 2]] [yield \$k]]]] [\$tb [- \$n [\$count \$s] -1]]]]]]\n[?def tb (\$n) [\$wa \$n]]\n[?def ctd impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' \'a;\']] [\$wa \$x]]]\n[\$ctd 30000]'
	},
	Shape{
		name: 'HL'
		step: 'H'
		neff: 4
		what: 'a [?rate-limit] max=3 inside an [?element] hole (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501, repro 1): 3 admitted on every arm, the hole refused'
		prog: '[?def hl impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]] [= \$e [?element "r" [?rate-limit name=\'hl\' max=3 per=60s \$i]]] [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?def k impure (\$i) [?match [\$hl \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]} {[\$k 4]} {[\$k 5]}\']'
	},
	Shape{
		name: 'HC'
		step: 'H'
		neff: 4
		what: 'a [?test-counter op=inc] inside an [?element] hole (the comment\'s repro 2): [r 1] [r 2] on every arm'
		prog: '[?def hc impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]] [= \$e [?element "r" [?test-counter name=hc op=inc]]] [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$x [\$hc 1]] [= \$y [\$hc 2]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HS'
		step: 'H'
		neff: 4
		what: 'a [?send] to a buffered channel inside an [?element] hole: two sends, the third receive times out on every arm'
		prog: '[?def hs impure (\$i \$ch) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                            [= \$e [?element "r" [?send \$i to=\$ch]]]\n                            [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$i]]\n[?let [= \$ch [?channel name="hc" buffer=64]] [= \$x [\$hs 1 \$ch]] [= \$y [\$hs 2 \$ch]]\n  [= \$r1 [?try-receive from=\$ch timeout=10ms]] [= \$r2 [?try-receive from=\$ch timeout=10ms]] [= \$r3 [?try-receive from=\$ch timeout=10ms]]\n  [?str \'{\$r1} {\$r2} {[?match \$r3 [case [err @code=\$c] \$c] [else \$r3]]}\']]'
	},
	Shape{
		name: 'HZ'
		step: 'H'
		neff: 4
		what: 'a [?sleep 1s mock] (the test clock) inside an [?element] hole: the hole refused'
		prog: '[?def hz impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                          [= \$e [?element "r" [?sleep 1s mock]]]\n                          [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$i]]\n[?let [= \$x [\$hz 1]] [= \$y [\$hz 2]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HA'
		step: 'H'
		neff: 4
		what: 'an [?await] of a handle the caller made, inside an [?element] hole: the hole refused'
		prog: '[?def ha impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                          [= \$e [?element "r" [?await \$f]]]\n                          [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?async 7]] [= \$x [\$ha 1 \$f]] [= \$y [\$ha 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HN'
		step: 'H'
		neff: 4
		what: 'a [?rate-limit] as an [?element]\'s NAME EXPRESSION (design-core413e G1, https://github.com/cx-home/cx-core-code/issues/418): 3 admitted on every arm, the hole refused'
		prog: '[?def hn impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element [?rate-limit name=\'hn\' max=3 per=60s \'r\'] \$i]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?def k impure (\$i) [?match [\$hn \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]} {[\$k 4]} {[\$k 5]}\']'
	},
	Shape{
		name: 'HP'
		step: 'H'
		neff: 4
		what: 'a [?test-counter] in a computed path step on a binding inside an [?element] hole (design-core413e G2): [r a] [r b] on every arm, the hole refused'
		prog: '[?def hp impure (\$i \$m) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" \$m.[?test-counter name=hp op=inc]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$m {1: \'a\', 2: \'b\', 3: \'c\', 4: \'d\'}] [= \$x [\$hp 1 \$m]] [= \$y [\$hp 2 \$m]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HF'
		step: 'Hd'
		neff: 4
		what: 'a closure value run by [?map … [using $f]] in an [?element] hole, its body a [?test-counter] (design-core413e G7): no read of the hole\'s text sees it — the hole guard raises before it acts and the run bails: [r 1] [r 2] on every arm'
		prog: '[?def hf impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?map (1) [using \$f]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [?test-counter name=hf op=inc]]] [= \$x [\$hf 1 \$f]] [= \$y [\$hf 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HFF'
		step: 'Hd'
		neff: 4
		what: 'HF through [?filter … [using $f]]: [r] [r 1] on every arm'
		prog: '[?def hff impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?filter (1) [using \$f]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [> [?test-counter name=hff op=inc] 1]]] [= \$x [\$hff 1 \$f]] [= \$y [\$hff 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HFR'
		step: 'Hd'
		neff: 4
		what: 'HF through [?reduce … [using $f] [init 0]]: [r 1] [r 2] on every arm'
		prog: '[?def hfr impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?reduce (1) [using \$f] [init 0]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn (\$s \$x) [?test-counter name=hfr op=inc]]] [= \$x [\$hfr 1 \$f]] [= \$y [\$hfr 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HFP'
		step: 'Hd'
		neff: 4
		what: 'a closure value run by [?map … [using $f] [par 2]] in an [?element] hole (design-core413e 15:17, g13): the workers carry the hole (https://github.com/cx-home/cx-core-code/issues/440), the directive refuses on its worker before it acts and the run bails: [r 1] [r 2] on every arm'
		prog: '[?def hfp impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?map (1) [using \$f] [par 2]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [?test-counter name=hfp op=inc]]] [= \$x [\$hfp 1 \$f]] [= \$y [\$hfp 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HPP'
		step: 'Hp'
		neff: 4
		what: 'a PURE closure value run by [?map … [using $f] [par 2]] in an [?element] hole (https://github.com/cx-home/cx-core-code/issues/440): the map fans out with the hole carried, nothing refuses and the run does not bail: [r 2 4] [r 2 4] on every arm'
		prog: '[?def hpp impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?map (1, 2) [using \$f] [par 2]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [* \$x 2]]] [= \$x [\$hpp 1 \$f]] [= \$y [\$hpp 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HFO'
		step: 'Hw'
		neff: 4
		what: 'a [?for … [par 2]] in an [?element] hole calling a closure value: [r 1] [r 2] on every arm (core main keeps the def on the walker; the [?for]-in-a-hole arm, P5, carries the hole into its workers the same way)'
		prog: '[?def hfo impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?for [in \$x (1)] [par 2] [yield [\$f \$x]]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [?test-counter name=hfo op=inc]]] [= \$x [\$hfo 1 \$f]] [= \$y [\$hfo 2 \$f]] [?str \'{\$x} {\$y}\']]'
	},
	Shape{
		name: 'HFE'
		step: 'Hd'
		neff: 4
		what: 'design-core413e g16 — a REAL bail, no test switch: the closure hole ([?map (1) [using $f]], a [?test-counter] body), then [$io-read-file] of a missing file answers an err the caller matches: the final count 3 on every arm (base 5; the guard bails the hole, effholebail 2)'
		prog: '[?def hfe impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?map (1) [using \$f]]]]]\n                           [= \$b [\$io-read-file \'@P@.missing\']] \$b]]\n[?def k impure (\$i \$f) [?match [\$hfe \$i \$f] [case [err @code=\$c] \'e\'] [else \'ok\']]]\n[?let [= \$f [?fn \$x [?test-counter name=hfe op=inc]]] [= \$x [\$k 1 \$f]] [= \$y [\$k 2 \$f]] [?str \'{\$x} {\$y} {[?test-counter name=hfe op=inc]}\']]'
	},
	Shape{
		name: 'RL'
		step: 'Gb'
		neff: 4
		what: '[?rate-limit] max=3 over 5 calls, its body two logged calls: 3 admitted, 2 CXER0151 (a token spent twice admits fewer)'
		prog: '[?def rl impure (\$i) [?rate-limit name=\'k\' max=3 per=60s [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$i};\']]] \$i]]]\n[?def k impure (\$i) [?match [\$rl \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]} {[\$k 4]} {[\$k 5]}\']'
	},
	Shape{
		name: 'RLE'
		step: 'Gb'
		neff: 4
		what: '[?rate-limit] max=1: the bucket empty at enter for calls 2 and 3 (the tree bails before acting)'
		prog: '[?def rle impure (\$i) [?rate-limit name=\'ke\' max=1 per=60s [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$i};\']]] \$i]]]\n[?def k impure (\$i) [?match [\$rle \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]}\']'
	},
	Shape{
		name: 'CB'
		step: 'Gb'
		neff: 3
		what: '[?circuit-breaker] min-samples=4 over a scripted ok/err sequence of 8 calls: CXER0150 first at call 5'
		prog: '[?def cb impure (\$i) [?circuit-breaker threshold=0.5 window=60s reset=30s min-samples=4 name=\'cb\' [?let [= \$a [\$io-append-file \'@P@\' [?str \'c{\$i};\']]] [?if [= [% \$i 2] 0] [then [/ \$i 0]] [else \$i]]]]]\n[?def k impure (\$i) [?match [\$cb \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]} {[\$k 4]} {[\$k 5]} {[\$k 6]} {[\$k 7]} {[\$k 8]}\']'
	},
	Shape{
		name: 'CBO'
		step: 'Gb'
		neff: 4
		what: '[?circuit-breaker] opened by an effect answering an err, open at enter for calls 2 and 3'
		prog: '[?def cbo impure (\$i) [?circuit-breaker threshold=0.5 window=60s reset=30s min-samples=1 name=\'cbo\' [?let [= \$a [\$io-append-file [?if [= \$i 1] [then \'/nonexistent-413/f\'] [else \'@P@\']] [?str \'o{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'p{\$i};\']]] \$i]]]\n[?def k impure (\$i) [?match [\$cbo \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?str \'{[\$k 1]} {[\$k 2]} {[\$k 3]}\']'
	},
	Shape{
		name: 'TO'
		step: 'Gb'
		neff: 4
		what: '[?timeout 100ms] over sleep 60 ms (a walked def, logged whole), a logged call, sleep 60 ms: CXER0141 on every arm'
		prog: '[?def slp impure (\$d) [?let [= \$_ [?sleep 60ms mock]] \$d]]\n[?def to impure (\$x) [?timeout 100ms [?let [= \$a [\$slp 1]] [= \$b [\$io-append-file \'@P@\' \'m;\']] [= \$c [\$slp 2]] [= \$d [\$io-append-file \'@P@\' \'n;\']] \$x]]]\n[?def k impure (\$i) [?match [\$to \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r [\$k 1]] [= \$t1 [?test-clock]] [?str \'{\$r} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'TOK'
		step: 'Gb'
		neff: 8
		what: '[?timeout 100ms] not expired (30 ms sleeps), then a clock advance of 200 ms before the next logged call: the closed region answers'
		prog: '[?def slp impure (\$d) [?let [= \$_ [?sleep 30ms mock]] \$d]]\n[?def adv impure (\$d) [?let [= \$_ [?test-clock advance=200ms]] \$d]]\n[?def tok impure (\$x) [?let [= \$r [?timeout 100ms [?let [= \$a [\$slp 1]] [= \$b [\$io-append-file \'@P@\' \'m;\']] [= \$c [\$slp 2]] [= \$d [\$io-append-file \'@P@\' \'n;\']] \$x]]] [= \$e [\$adv 1]] [= \$z [\$io-append-file \'@P@\' \'z;\']] \$r]]\n[?def k impure (\$i) [?match [\$tok \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r [\$k 1]] [= \$t1 [?test-clock]] [?str \'{\$r} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'TOX'
		step: 'Gb'
		neff: 6
		what: 'an outer [?timeout 100ms] fired around an inner [?timeout 200ms] that did not: the replayed cancellation is the outer\'s (the fired flag in the OPEN entry)'
		prog: '[?def slp impure (\$d) [?let [= \$_ [?sleep 60ms mock]] \$d]]\n[?def tox impure (\$x) [?timeout 100ms [?let [= \$r [?timeout 200ms [?let [= \$a [\$io-append-file \'@P@\' \'i;\']] [= \$b [\$slp 1]] [= \$c [\$io-append-file \'@P@\' \'j;\']] [= \$d [\$slp 2]] [= \$e [\$io-append-file \'@P@\' \'k;\']] \$x]]] [= \$o [\$io-append-file \'@P@\' \'o;\']] \$r]]]\n[?def k impure (\$i) [?match [\$tox \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r [\$k 1]] [= \$t1 [?test-clock]] [?str \'{\$r} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'RT'
		step: 'Gb'
		neff: 3
		what: '[?retry max=3 delay=10ms exponential] whose body fails twice: 3 attempts, the clock +30 ms'
		prog: '[?def rt impure (\$n) [?retry max=3 delay=10ms backoff=exponential jitter=none [?let [= \$a [\$io-append-file \'@P@\' \'A;\']] [= \$s [\$io-size \'@P@\']] [?if [< [/ \$s 2] \$n] [then [/ \$n 0]] [else [/ \$s 2]]]]]]\n[?def k impure (\$i) [?match [\$rt \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r [\$k 3]] [= \$t1 [?test-clock]] [?str \'{\$r} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'RT1'
		step: 'Gb'
		neff: 4
		what: '[?retry] whose attempt 1 succeeds: 1 attempt, the clock +0'
		prog: '[?def rt impure (\$n) [?retry max=3 delay=10ms backoff=exponential jitter=none [?let [= \$a [\$io-append-file \'@P@\' \'A;\']] [= \$s [\$io-size \'@P@\']] [?if [< [/ \$s 2] \$n] [then [/ \$n 0]] [else [/ \$s 2]]]]]]\n[?def k impure (\$i) [?match [\$rt \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r [\$k 1]] [= \$t1 [?test-clock]] [?str \'{\$r} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'NEST'
		step: 'Gb'
		neff: 11
		what: 'the lane\'s nest rate-limit > retry > timeout > circuit-breaker over two logged calls and an impure def call; ok, err (retried, the breaker trips), open, rate-limited'
		prog: '[?def leaf impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'L{\$x};\']]] \$x]]\n[?def nest impure (\$i) [?rate-limit name=\'nr\' max=3 per=60s [?retry max=2 delay=10ms backoff=exponential jitter=none [?timeout 1s [?circuit-breaker threshold=0.5 window=60s reset=30s min-samples=3 name=\'nc\' [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$i};\']]] [= \$c [\$leaf \$i]] [?if [= \$i 2] [then [/ \$i 0]] [else \$c]]]]]]]]\n[?def k impure (\$i) [?match [\$nest \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r1 [\$k 1]] [= \$r2 [\$k 2]] [= \$r3 [\$k 3]] [= \$r4 [\$k 4]] [= \$t1 [?test-clock]] [?str \'{\$r1} {\$r2} {\$r3} {\$r4} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'NEST1'
		step: 'Gb'
		neff: 11
		what: 'NEST\'s ok call alone'
		prog: '[?def leaf impure (\$x) [?let [= \$a [\$io-append-file \'@P@\' [?str \'L{\$x};\']]] \$x]]\n[?def nest impure (\$i) [?rate-limit name=\'nr\' max=3 per=60s [?retry max=2 delay=10ms backoff=exponential jitter=none [?timeout 1s [?circuit-breaker threshold=0.5 window=60s reset=30s min-samples=3 name=\'nc\' [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' [?str \'b{\$i};\']]] [= \$c [\$leaf \$i]] [?if [= \$i 2] [then [/ \$i 0]] [else \$c]]]]]]]]\n[?def k impure (\$i) [?match [\$nest \$i] [case [err @code=\$c] \$c] [else \'ok\']]]\n[?let [= \$t0 [?test-clock]] [= \$r1 [\$k 1]] [= \$t1 [?test-clock]] [?str \'{\$r1} {[- \$t1 \$t0]}\']]'
	},
	Shape{
		name: 'BTW'
		step: 'G'
		neff: 8
		what: 'two sibling regions with a logged call between them and one after'
		prog: '[?def btw impure (\$i) [?let [= \$r [?rate-limit name=\'b1\' max=5 per=60s [?let [= \$a [\$io-append-file \'@P@\' \'x;\']] 1]]] [= \$m [\$io-append-file \'@P@\' \'m;\']] [= \$s [?circuit-breaker threshold=0.5 window=60s reset=30s min-samples=10 name=\'b2\' [?let [= \$b [\$io-append-file \'@P@\' \'y;\']] 2]]] [= \$z [\$io-append-file \'@P@\' \'z;\']] [+ \$r \$s]]]\n[\$btw 1]'
	},
	Shape{
		name: 'HFRL'
		step: 'Hd'
		neff: 4
		what: 'the HF shape with the closure body a [?rate-limit name=k max=3 per=60s] its own [?match] catches (design-core413e 16:27 item 3: a policy form met by the walker inside a hole): the guard raises, the abort counter bails the hole whatever the [?match] made of it — [r y] x3 [r n] x2 on every arm (base: [r y] [r n] x4 at bail arm 2)'
		prog: '[?def hfrl impure (\$i \$f) [?let [= \$a [\$io-append-file \'@P@\' [?str \'h{\$i};\']]]\n                           [= \$e [?element "r" [?splice [?map (1) [using \$f]]]]]\n                           [= \$b [\$io-append-file \'@P@\' [?str \'g{\$i};\']]] \$e]]\n[?let [= \$f [?fn \$x [?match [?rate-limit name=\'k\' max=3 per=60s \'y\'] [case [err @code=\$c] \'n\'] [else \'y\']]]] [?str \'{[\$hfrl 1 \$f]} {[\$hfrl 2 \$f]} {[\$hfrl 3 \$f]} {[\$hfrl 4 \$f]} {[\$hfrl 5 \$f]}\']]'
	},
]

struct Arm {
	rc    int
	out   string
	file  string
	stats map[string]int
	raw   string
}

fn clock_vals(s string) []string {
	mut r := []string{}
	mut i := 0
	for {
		a := s.index_after('<c>', i) or { break }
		b := s.index_after('</c>', a) or { break }
		r << s[a + 3..b]
		i = b + 4
	}
	return r
}

fn norm(s string) string {
	mut t := s
	for v in clock_vals(s) {
		t = t.replace('<c>${v}</c>', '<c>*</c>')
	}
	return t
}

fn run_arm(cx string, sh Shape, envs string, dir string, tag string) Arm {
	// one path length in every arm: an err's column counts the path's bytes
	d := os.join_path(dir, '${sh.name}-${tag}' + '_'.repeat(8 - tag.len))
	os.mkdir_all(d) or { panic(err) }
	p := os.join_path(d, 'P')
	q := os.join_path(d, 'Q')
	os.write_file(q, 'l1\nl2\nl3\n') or { panic(err) }
	src := os.join_path(d, 'p.cx')
	os.write_file(src, sh.prog.replace('@P@', p).replace('@Q@', q)) or { panic(err) }
	ef := os.join_path(d, 'err')
	fl := if sh.name.ends_with('strict') { '--strict ' } else { '' }
	r := os.execute('${envs} CX_EFF_STATS=1 ${os.quoted_path(cx)} --allow-all ${fl}${os.quoted_path(src)} 2> ${os.quoted_path(ef)}')
	errs := os.read_file(ef) or { '' }
	mut st := map[string]int{}
	for line in errs.split_into_lines() {
		if line.starts_with('eff ') {
			for kv in line[4..].split(' ') {
				f := kv.split('=')
				if f.len == 2 {
					st[f[0]] = f[1].int()
				}
			}
		}
	}
	file := os.read_file(p) or { '' }
	// the shape's own temp paths out of the answer (an err names them)
	return Arm{
		rc:    r.exit_code
		out:   r.output.trim_space().replace(d, '@D@')
		file:  file
		stats: st
		raw:   errs.trim_space()
	}
}

fn arms_of(sh Shape) [][]string {
	mut a := [['C', ''], ['C0', 'CX_NATIVE=0']]
	ks := if sh.neff > 8 {
		[0, 1, 2, 255, 256, 257, sh.neff - 1, sh.neff]
	} else {
		[]int{len: sh.neff + 2, init: index}
	}
	for k in ks {
		a << ['B${k}', 'CX_EFF_BAIL_AT=${k}']
	}
	return a
}

fn tmp_dir(t string) string {
	dir := os.join_path(os.temp_dir(), 'cx_${t}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// one clock read: the value the caller prints is the one the body wrote
fn one_read(sh Shape, tag string, a Arm) {
	ov := clock_vals(a.out)
	fv := clock_vals(a.file)
	if ov.len > 0 {
		assert fv.len > 0 && ov[ov.len - 1] == fv[fv.len - 1], '${sh.name} ${tag}: the clock read twice: printed ${ov} wrote ${fv}'
	}
}

fn test_every_arm_equals_the_walker() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_eq')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for sh in shapes {
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		if 'unread' !in w.stats {
			bad << '${sh.name} W: no CX_EFF_STATS line: ${w.raw}'
			continue
		}
		one_read(sh, 'W', w)
		for arm in arms_of(sh) {
			c := run_arm(cx, sh, arm[1], dir, arm[0])
			tag := '${sh.name} ${arm[0]}'
			one_read(sh, arm[0], c)
			if norm(c.file) != norm(w.file) {
				bad << '${tag}: file ${c.file.len} bytes `${c.file#[..160]}` vs walker `${w.file#[..160]}`'
			}
			if norm(c.out) != norm(w.out) {
				bad << '${tag}: stdout `${c.out#[..160]}` vs walker `${w.out#[..160]}`'
			}
			if c.rc != w.rc {
				bad << '${tag}: exit ${c.rc} vs walker ${w.rc}'
			}
			if c.stats['unread'] != 0 || c.stats['refused'] != 0 || 'unread' !in c.stats {
				bad << '${tag}: ${c.raw#[..200]}'
			}
			// a bail that never fires would pass as equal: on a tree shape B1 bails and replays
			if arm[0] == 'B1' && sh.step[..1] in ['A', 'B', 'G'] && sh.neff >= 1
				&& (c.stats['bails'] < 1 || c.stats['replayed'] < 1) {
				bad << '${tag}: the bail did not fire and replay: ${c.raw#[..200]}'
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
}

fn tree_rows(step string) {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_tree${step}')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for sh in shapes {
		if sh.step[..1] != step && !(step == 'A' && sh.step == 'W') {
			continue
		}
		c := run_arm(cx, sh, 'X413=1', dir, 'C')
		n := c.stats['impure_tree_runs']
		if sh.step == 'W' {
			if n != 0 {
				bad << '${sh.name}: impure_tree_runs=${n}, the walker\'s shape'
			}
		} else if n == 0 || (c.stats['bails'] != 0 && sh.neff <= 256 && sh.step.len == 1) {
			// a shape past the log's bound (T) bails at the bound by design,
			// an Ab shape at its err or lazy answer
			bad << '${sh.name} (${sh.what}): ${c.raw#[..200]}'
		}
	}
	assert bad.len == 0, 'not on the tree with no bail:\n' + bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501: a
// walker hole of an impure def's tree holding an effect-point directive (the
// purity checker's impure_dirs_ro list) ran it unlogged inside the run, and a
// later bail's walker re-run ran it again — red on core main 91186e474 (HL and
// HC act twice at a bail, every H row's hole taken). The hole is refused: the
// def keeps the walker, and CX_EFF_STATS names it (`effhole <def> [?<dir>]`)
fn test_a_hole_with_an_effect_directive_keeps_the_walker() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_hole')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for sh in shapes {
		if sh.step != 'H' {
			continue
		}
		c := run_arm(cx, sh, 'X413=1', dir, 'C')
		if !c.raw.split_into_lines().any(it.starts_with('effhole ${sh.name.to_lower()} ')) {
			bad << '${sh.name} (${sh.what}): no effhole line for ${sh.name.to_lower()}: ${c.raw#[..300]}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/418 layer 1: a closure value
// run in a hole (Hd rows) holds an effect-point directive no read of the
// hole's text sees — the hole guard raises before it acts and the run bails
// (CX_EFF_STATS effholebail); with the guard off (CX_EFF_HOLE_GUARD=0, the
// mutant) the rows must read the directive acted twice at a bail arm
fn test_a_hole_guard_bails_a_closure_effect() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_hguard')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for sh in shapes {
		if sh.step != 'Hd' {
			continue
		}
		hl := os.join_path(dir, '${sh.name}-holelog')
		c := run_arm(cx, sh, 'CX_EFF_HOLE_LOG=${os.quoted_path(hl)}', dir, 'C')
		nb := c.raw.split_into_lines().filter(it.starts_with('effholebail ') && it.fields().len == 2)
		if nb.len != 1 || nb[0].fields()[1].int() < 1 {
			bad << '${sh.name} (${sh.what}): no effholebail count: ${c.raw#[..300]}'
		}
		// the guard's bail is in CX_EFF_HOLE_LOG too, one line a bail naming
		// the def, so a suite's processes are swept without a stats line
		// (design-core413e 16:48, https://github.com/cx-home/cx-core-code/issues/418)
		lg := (os.read_file(hl) or { '' }).split_into_lines().filter(it.starts_with('effholebail ${sh.name.to_lower()} '))
		if lg.len < 1 {
			bad << '${sh.name}: no effholebail ${sh.name.to_lower()} line in CX_EFF_HOLE_LOG: `${os.read_file(hl) or { '' }}`'
		}
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		mut differ := false
		for k in 1 .. sh.neff + 1 {
			m := run_arm(cx, sh, 'CX_EFF_HOLE_GUARD=0 CX_EFF_BAIL_AT=${k}', dir, 'M${k}')
			if norm(m.out) != norm(w.out) || norm(m.file) != norm(w.file) {
				differ = true
			}
		}
		if !differ {
			bad << '${sh.name}: the guard-off mutant reads equal to the walker on every bail arm — the row does not see the guard'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/440: a [par] map in a hole
// whose closure holds no effect (row HPP) fans out — its workers carry the
// hole — and the run stays on the tree with no bail; before, the fan-out
// itself refused in an open hole (https://github.com/cx-home/cx-core-code/issues/418)
// and every such run bailed to the walker (an 'effholebail hpp' line)
fn test_a_pure_par_map_in_a_hole_fans_out_with_no_bail() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_hpar')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := shapes.filter(it.name == 'HPP')[0]
	hl := os.join_path(dir, 'HPP-holelog')
	c := run_arm(cx, sh, 'CX_EFF_HOLE_LOG=${os.quoted_path(hl)}', dir, 'C')
	log := os.read_file(hl) or { '' }
	lg := log.split_into_lines().filter(it.starts_with('effholebail hpp'))
	assert c.stats['impure_tree_runs'] != 0, 'HPP runs on the tree: ${c.raw#[..300]}'
	assert lg.len == 0, 'HPP: the hole bailed (${lg.len} effholebail hpp lines): `${log}`'
	w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
	assert norm(c.out) == norm(w.out) && norm(c.file) == norm(w.file), 'HPP answers as the walker: `${c.out}` `${w.out}`'
}

// https://github.com/cx-home/cx-core-code/issues/418: EVERY effect-point
// directive head — read from the purity checker's impure_directive_table and
// the evaluator's dir_ext_names in the source, so a new head cannot be
// missed — in an [?element] child of an impure def with a logged call before
// and after: the hole is refused (effhole hd [?<head>]) and the def keeps the
// walker (impure_tree_runs 0). Red on core main 91186e474: every head but
// [?eval]'s bare form runs on the tree
fn test_every_effect_head_in_a_hole_keeps_the_walker() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_heads')
	defer {
		os.rmdir_all(dir) or {}
	}
	code := os.join_path(os.dir(@FILE), '..', 'code')
	pc := os.read_file(os.join_path(code, 'purity_checker.v')) or { panic(err) }
	sl := os.read_file(os.join_path(code, 'stdlib_slots.v')) or { panic(err) }
	tb := pc.all_after('fn impure_directive_table() map[string]bool {').all_before('\n}\n')
	mut heads := []string{}
	for part in tb.split("'?")[1..] {
		heads << part.all_before("'")
	}
	ext := sl.all_after('pub const dir_ext_names = [').all_before(']')
	for part in ext.split("'") {
		if part.len > 0 && part[0].is_letter() && part !in heads {
			heads << part
		}
	}
	assert heads.len >= 43, 'read ${heads.len} heads: ${heads}'
	mut bad := []string{}
	for h in heads {
		form := if h == 'eval' { '[?eval [a]]' } else { '[?${h}]' }
		sh := Shape{
			name: 'HD-${h}'
			step: 'H'
			neff: 2
			prog: '[?def hd impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' \'h;\']] [= \$e [?element "r" ${form}]] [= \$b [\$io-append-file \'@P@\' \'g;\']] \$i]]\n[\$hd 1]'
		}
		c := run_arm(cx, sh, 'X413=1', dir, 'C')
		if !c.raw.split_into_lines().any(it == 'effhole hd [?${h}]') || c.stats['impure_tree_runs'] != 0 {
			bad << '${h}: ${c.raw#[..240]}'
		}
	}
	assert bad.len == 0, 'a head in a hole not refused (${bad.len} of ${heads.len}):\n' + bad.join('\n')
}

// red until DESIGN-413 step A: a leaf impure def runs on the compiled tree
fn test_step_a_leaf_impure_def_on_the_tree() {
	tree_rows('A')
}

// red until DESIGN-413 step B: impure calls inside the run
fn test_step_b_impure_calls_inside_the_run() {
	tree_rows('B')
}

// a refused replayed call (CX_EFF_REFUSE_AT=r: the r-th call the re-run reaches
// refuses) poisons the held log — every later call of that re-run refuses
// rather than act again: the file is a prefix of the walker's, nothing twice
fn test_a_refused_replay_acts_nothing_again() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_refuse')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	// Q3's marks are two bytes an effect: a bail at k acted k of them; N1 and
	// S7 (design-core413b's 16:06 read) are read for the prefix alone, and so
	// is one shape of each form kind P3 put on the tree (an element literal,
	// a walker-read builtin, its argument's effect, a [?to-sequence], a
	// labelled module-member call, a labelled sibling call)
	// NEST1 and BTW (DESIGN-413 R row RF): a refusal at a region's OPEN or
	// CLOSED entry poisons the re-run — no later logged call and no form acts;
	// P5's forms: the tree's [?element] arm (EK, ELI, AU), [\$name] (NA), a
	// [?for] in a hole (FH)
	for name in ['Q3', 'N1', 'S7', 'EL', 'EL2', 'NM', 'NE', 'TS', 'MP', 'LM', 'N4n', 'NEST1', 'BTW', 'EK', 'ELI', 'AU', 'NA', 'FH'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		if name == 'Q3' {
			assert w.file == 'a;b;c;'
		}
		kmax := if sh.step[..1] == 'G' { sh.neff } else if sh.neff < 3 { sh.neff } else { 3 }
		for k in 1 .. kmax + 1 {
			if sh.step[..1] == 'G' {
				// exact, no bound (design-core413e 16:27 item 1): a closed region is
				// one entry, so the log may be shorter than k — each refusal point r
				// reads EITHER a refusal with the file a prefix of the walker's, OR
				// exactly the plain bail arm k (the point never reached); a bail arm
				// that bailed has at least one r that refuses
				b := run_arm(cx, sh, 'CX_EFF_BAIL_AT=${k}', dir, 'k${k}')
				mut any := false
				for r in 1 .. k + 1 {
					c := run_arm(cx, sh, 'CX_EFF_BAIL_AT=${k} CX_EFF_REFUSE_AT=${r}', dir, 'k${k}r${r}')
					if c.stats['refused'] >= 1 {
						any = true
						if !norm(w.file).starts_with(norm(c.file)) {
							bad << '${name} bail ${k} refuse ${r}: file `${c.file#[..160]}` (walker `${w.file#[..160]}`)'
						}
					} else if norm(c.out) != norm(b.out) || norm(c.file) != norm(b.file) || c.rc != b.rc {
						bad << '${name} bail ${k} refuse ${r}: no refusal and not the plain bail arm: `${c.out#[..120]}` vs `${b.out#[..120]}`'
					}
				}
				if b.stats['bails'] >= 1 && !any {
					bad << '${name} bail ${k}: no refusal point refused: ${b.raw#[..200]}'
				}
				continue
			}
			for r in 1 .. k + 1 {
				c := run_arm(cx, sh, 'CX_EFF_BAIL_AT=${k} CX_EFF_REFUSE_AT=${r}', dir, 'k${k}r${r}')
				if !norm(w.file).starts_with(norm(c.file)) || (name == 'Q3' && c.file.len < 2 * k) {
					bad << '${name} bail ${k} refuse ${r}: file `${c.file#[..160]}` (walker `${w.file#[..160]}`)'
				}
				if c.stats['refused'] < 1 {
					bad << '${name} bail ${k} refuse ${r}: no refusal read: ${c.raw#[..200]}'
				}
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/413 P5 (DESIGN-413 R (c)):
// the lane's walker holes into tree arms — an [?element] the tree builds and
// [\$name] read no walker hole on the impure tree (CX_EFF_STATS=1 holes=0),
// a [?for] in an effect-free hole keeps its def on the tree; red on core
// main 91186e474 (holes > 0, or impure_tree_runs=0)
fn test_p5_holes_into_tree_arms() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_p5')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for name in ['EK', 'EKA', 'ELI', 'AU', 'NA', 'FH'] {
		sh := shapes.filter(it.name == name)[0]
		c := run_arm(cx, sh, 'X413=1', dir, 'P5')
		if c.stats['impure_tree_runs'] == 0 || c.stats['bails'] != 0 {
			bad << '${name}: not on the tree with no bail: ${c.raw#[..200]}'
		}
		if name !in ['FH', 'AU'] && ('holes' !in c.stats || c.stats['holes'] != 0) {
			bad << '${name}: a walker hole read (holes): ${c.raw#[..200]}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7602729900: the
// comment's repro verbatim answers a number (no err) on every arm, nothing refused
fn test_nested_impure_defs_answer_on_every_arm() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_nest')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := Shape{
		name: 'NR'
		neff: 6
		prog: '[?lib \'cx-stdlib/prof\' as=prof]\n[?def ns impure (\$f) [?let [= \$t0 [\$prof:now-cpu-ns]] [= \$_r [\$f]] [= \$t1 [\$prof:now-cpu-ns]] [- \$t1 \$t0]]]\n[?def least impure (\$f) [\$min ([\$ns \$f], [\$ns \$f], [\$ns \$f])]]\n[?let [= \$xs [?to-sequence [?for [in \$i [\$range 1 4000]] [yield [\$i, 1]]]]]\n  [\$least [?fn () [\$count [\$distinct \$xs]]]]]'
	}
	mut bad := []string{}
	mut arms := [['W', 'CX_COMPILED_DEFS=0']]
	arms << arms_of(sh)
	for arm in arms {
		c := run_arm(cx, sh, arm[1], dir, arm[0])
		if c.rc != 0 || c.out.int() <= 0 || c.out.contains('err') {
			bad << '${arm[0]}: rc ${c.rc} `${c.out#[..200]}`'
		}
		if c.stats['refused'] != 0 || c.stats['unread'] != 0 {
			bad << '${arm[0]}: ${c.raw#[..200]}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// red until DESIGN-413 R (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7628163667):
// a def whose body holds [?rate-limit] / [?retry] / [?timeout] / [?circuit-breaker]
// runs on the tree, each form one logged region
fn test_policy_forms_run_on_the_tree() {
	tree_rows('G')
}

// DESIGN-413 R row BTW: a bail between two sibling regions answers the first
// from its CLOSED entry (regions_closed), and the second acts once
fn test_a_closed_region_answers_the_rerun() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_btw')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := shapes.filter(it.name == 'BTW')[0]
	// the bail right after the first region's close (OPEN, x, close: a close
	// is an append) — the CLOSED entry is the log's last
	c := run_arm(cx, sh, 'CX_EFF_BAIL_AT=3', dir, 'B3')
	assert c.file == 'x;m;y;z;' && c.out == '3', '${c.file} ${c.out}'
	assert c.stats['regions_closed'] >= 1 && c.stats['replayed'] >= 1, c.raw
}

// DESIGN-413 R row MUT: with CX_EFF_REGION_NOLOG=1 (the tree appends no region
// entry) RL, CB, TO, TOK, RT, RT1 and NEST1 each read different from the walker on at
// least one arm — the rows see the defect the region entries close
fn test_the_rows_see_an_unlogged_region() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_mut')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut blind := []string{}
	for name in ['RL', 'CB', 'TO', 'TOK', 'RT', 'RT1', 'NEST1'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		mut seen := 0
		for arm in arms_of(sh) {
			c := run_arm(cx, sh, 'CX_EFF_REGION_NOLOG=1 ${arm[1]}', dir, 'M${arm[0]}')
			if norm(c.file) != norm(w.file) || norm(c.out) != norm(w.out) || c.rc != w.rc
				|| c.stats['unread'] != 0 || c.stats['refused'] != 0 {
				seen++
			}
		}
		if seen == 0 {
			blind << name
		}
	}
	assert blind.len == 0, 'rows that do not see an unlogged region: ${blind}'
}

// DESIGN-413 R mutant 2 (design-core413d 12:55 (C)): CX_EFF_REGION_NOLOG=2 logs
// the entries but the walker's re-run takes an OPEN region as live — the enter
// acts again. RL, CB and TO must then differ from the walker by the COUNT
// (admitted calls, the call CXER0150 reads at, CXER0141) on at least one arm,
// with nothing refused: the rows see a token / sample / deadline spent twice
fn test_the_rows_count_an_open_region_acted_twice() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_mut2')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut blind := []string{}
	for name in ['RL', 'CB', 'TO'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		mut seen := []string{}
		for arm in arms_of(sh) {
			c := run_arm(cx, sh, 'CX_EFF_REGION_NOLOG=2 ${arm[1]}', dir, 'N${arm[0]}')
			if norm(c.out) != norm(w.out) && c.stats['refused'] == 0 && !c.out.contains('CXER0001') {
				seen << '${arm[0]}: `${c.out#[..120]}`'
			}
		}
		println('mutant 2 ${name}: walker `${w.out#[..120]}`; differ by the count on ${seen}')
		if seen.len == 0 {
			blind << name
		}
	}
	assert blind.len == 0, 'rows that do not count an OPEN region acted twice: ${blind}'
}

// https://github.com/cx-home/cx-core-code/issues/424: a self tail recursion
// of an impure def whose every hop makes logged calls (the flow saga's
// `loop`: an impure def call, then the hop) kept one run for all its hops — the
// log grew to eff_log_max, the run bailed there and the walker ran the loop
// again over 255 logged answers (+20 % peak RSS and time on flow saga 300).
// Each hop after a logged call is a fresh run (EffHop): no bail, no replay,
// the file the walker's. Red on core main 13efdcaf8 (bails=1 replayed=1).
fn test_a_self_tail_loop_of_impure_calls_never_bails_at_the_log_bound() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_hop424')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := Shape{
		name: 'H424'
		step: 'A'
		neff: 600
		what: 'a self-tail loop of 300 hops, each calling an impure def that makes two effects'
		prog: '[?def one impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' \'b;\']] 1]]\n[?def loop impure (\$i \$n \$d) [?if [> \$i \$n] [then \$d] [else [\$loop [+ \$i 1] \$n [+ \$d [\$one \$i]]]]]]\n[\$loop 1 300 0]'
	}
	w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
	c := run_arm(cx, sh, '', dir, 'C')
	assert c.file == w.file, 'file ${c.file.len} bytes vs walker ${w.file.len}'
	assert c.out == w.out && c.out.contains('300'), 'stdout `${c.out}` vs walker `${w.out}`'
	assert c.stats['impure_tree_runs'] > 0, 'not on the tree: ${c.raw#[..200]}'
	assert c.stats['bails'] == 0 && c.stats['replayed'] == 0, 'bailed and replayed: ${c.raw#[..200]}'
	// a forced bail inside a later hop's run replays that run only, from its arguments
	b := run_arm(cx, sh, 'CX_EFF_BAIL_AT=2', dir, 'B2')
	assert b.file == w.file, 'B2: file ${b.file.len} bytes vs walker ${w.file.len}'
	assert b.out == w.out, 'B2: stdout `${b.out}` vs walker `${w.out}`'
	assert b.stats['unread'] == 0 && b.stats['refused'] == 0, 'B2: ${b.raw#[..200]}'
}

// https://github.com/cx-home/cx-core-code/issues/432 JUDGE-432 (5), slices S8 /
// S9: Rule N holds at a region's close. Each FWG shape (a refusal noted inside
// a [?timeout] / [?retry] / [?rate-limit] / [?circuit-breaker] body, the
// region's close the next acting point) reads the walker's file, stdout and
// exit with nothing refused; the breaker's sequence reads its first call's
// success counted once. CX_EFF_NOTE_BAIL=0 (the mutant arm) reads the old
// failure, which is silent: the walker's stdout and exit, the file empty.
fn test_a_noted_refusal_bails_before_a_regions_close() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_noteg')
	defer {
		os.rmdir_all(dir) or {}
	}
	want := {
		'FWGT': 'L1;L2;L3;L4;L5;'
		'FWGR': 'L1;L2;L3;L4;L5;'
		'FWGL': 'L1;L2;L1;L2;L3;'
		'FWGC': 'L1;L2;L3;L4;L5;'
	}
	mut bad := []string{}
	for name in ['FWGT', 'FWGR', 'FWGL', 'FWGC'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		if w.file != want[name] {
			bad << '${name} W: file `${w.file}`'
		}
		if name == 'FWGL' && !w.out.contains('ok ok cx-err:CXER0151') {
			bad << 'FWGL W: stdout `${w.out#[..160]}`'
		}
		if name == 'FWGC'
			&& !w.out.contains('ok cx-err:CXER0101 cx-err:CXER0101 cx-err:CXER0150 cx-err:CXER0150') {
			bad << 'FWGC W: stdout `${w.out#[..160]}`'
		}
		c := run_arm(cx, sh, '', dir, 'C')
		if norm(c.file) != norm(w.file) || norm(c.out) != norm(w.out) || c.rc != w.rc
			|| c.stats['refused'] != 0 || c.stats['unread'] != 0 {
			bad << '${name} C: file ${c.file.len} bytes vs ${w.file.len}, stdout `${c.out#[..120]}` vs `${w.out#[..120]}`, exit ${c.rc} vs ${w.rc}: ${c.raw#[..240]}'
		}
		if c.stats['bails'] < 1 || c.stats['replayed'] < 1 {
			bad << '${name} C: no bail and replay (the refusal was not noted in a tree run): ${c.raw#[..240]}'
		}
		m := run_arm(cx, sh, 'CX_EFF_NOTE_BAIL=0', dir, 'M')
		if m.file.len != 0 || norm(m.out) != norm(w.out) || m.rc != w.rc {
			bad << '${name} M (CX_EFF_NOTE_BAIL=0): the mutant reads no old failure: file ${m.file.len} bytes, out `${m.out#[..160]}`: ${m.raw#[..200]}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/432 DESIGN-432 Rule N: an
// effectful run makes no call after a refusal was noted in it. FWS bails at
// the close (after the refused write) and the re-run replays the open alone:
// the file whole, one bail, one replay, nothing refused. CX_EFF_NOTE_BAIL=0
// (the mutant arm) turns the rule off and reads the old failure: the run acts
// the close, the re-run meets it at the first write (refused, the file empty).
fn test_a_noted_refusal_bails_before_the_next_effect() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_note')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut bad := []string{}
	for name in ['FWS', 'FWL'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		c := run_arm(cx, sh, '', dir, 'C')
		if norm(c.file) != norm(w.file) || c.rc != w.rc || c.stats['refused'] != 0
			|| c.stats['unread'] != 0 {
			bad << '${name} C: file ${c.file.len} bytes vs ${w.file.len}, exit ${c.rc} vs ${w.rc}: ${c.raw#[..240]}'
		}
		if name == 'FWS' {
			if w.file != 'L1;L2;L3;L4;L5;' {
				bad << 'FWS W: file `${w.file}`'
			}
			if c.stats['bails'] != 1 || c.stats['replayed'] != 1 {
				bad << 'FWS C: not one bail and one replay: ${c.raw#[..240]}'
			}
			m := run_arm(cx, sh, 'CX_EFF_NOTE_BAIL=0', dir, 'M')
			if m.file.len != 0 || m.stats['refused'] < 1 || !m.out.contains('CXER0001') {
				bad << 'FWS M (CX_EFF_NOTE_BAIL=0): the mutant reads no old failure: file ${m.file.len} bytes, out `${m.out#[..160]}`: ${m.raw#[..200]}'
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// https://github.com/cx-home/cx-core-code/issues/433 DESIGN-433 Rule G: while
// an effectful run is open the guard is lifted only by that run's logged effect
// points. The walker's bytes are held in a table, so a program that failed on
// both sides could not pass as equal. Each shape's default arm (native on) and
// CX_NATIVE=0 arm hold the walker's file, stdout and exit with nothing refused
// or unread (test_every_arm_equals_the_walker reads the bail arms). S3:
// CX_EFF_LIFT_GUARD=0 (the mutant arm) reads FWMS's old failure — the map's
// writes twice, 27 bytes, exit 0 — so the row reads the rule and nothing else.
fn test_no_unlogged_guard_lift_inside_an_effectful_run() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_ruleg433')
	defer {
		os.rmdir_all(dir) or {}
	}
	want := {
		'FWM':  ['L1;L2;L3;L4;L5;', '5']
		'FWMS': ['M1;M2;M3;L1;L2;L3;', '3/3']
		'FWMN': ['N1;N2;N3;L1;L2;L3;', '3/3']
		'FWMH': ['L1;L2;L3;', '3/3']
	}
	mut bad := []string{}
	for name in ['FWM', 'FWMS', 'FWMN', 'FWMH'] {
		sh := shapes.filter(it.name == name)[0]
		w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
		if w.file != want[name][0] || !w.out.contains(want[name][1]) || w.rc != 0 {
			bad << '${name} W: file `${w.file}` stdout `${w.out#[..160]}` exit ${w.rc}'
		}
		for tag, envs in {
			'C':  ''
			'C0': 'CX_NATIVE=0'
		} {
			c := run_arm(cx, sh, envs, dir, tag)
			if norm(c.file) != norm(w.file) || norm(c.out) != norm(w.out) || c.rc != w.rc
				|| c.stats['refused'] != 0 || c.stats['unread'] != 0 {
				bad << '${name} ${tag}: file ${c.file.len} bytes `${c.file#[..80]}` vs ${w.file.len}, stdout `${c.out#[..120]}` vs `${w.out#[..120]}`, exit ${c.rc} vs ${w.rc}: ${c.raw#[..240]}'
			}
		}
	}
	sh := shapes.filter(it.name == 'FWMS')[0]
	m := run_arm(cx, sh, 'CX_EFF_LIFT_GUARD=0', dir, 'M')
	if m.file != 'M1;M2;M3;M1;M2;M3;L1;L2;L3;' || m.rc != 0 {
		bad << 'FWMS M (CX_EFF_LIFT_GUARD=0): the mutant reads no old failure: file ${m.file.len} bytes `${m.file#[..80]}`, exit ${m.rc}: ${m.raw#[..200]}'
	}
	assert bad.len == 0, bad.join('\n')
}


// https://github.com/cx-home/cx-core-code/issues/426 (DESIGN design-core422b,
// test 1, restated for D2 alone by the judge's re-cut design,
// issuecomment-7668747885): with native code off the saga's impure $one is
// sent to the forwarder arm, which bails the caller's run three times; the
// bail rule then hands the saga's $loop to the walker (flow saga 300
// CX_NATIVE=0 peak RSS 33.3 -> 44.5 MB). The bail rule is a refusal the tree
// makes before its run (cd_tree_refuses), so the walker loops the tail call:
// the deepest call level of its impure def calls stays under 10 over 300
// hops, and the file and the answer are the walker's. Red on core main
// b8fae7fb0 (walk_depth=201). D1 (the forwarder arm asks its positive mark)
// is not in this cut.
fn test_a_native_off_saga_loop_the_bail_rule_takes_stays_flat_on_the_walker() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_off426')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := Shape{
		name: 'N426'
		step: 'A'
		neff: 600
		what: 'a self-tail loop of 300 hops under CX_NATIVE=0, each calling an impure def that makes two effects'
		prog: '[?def one impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' \'b;\']] 1]]\n[?def loop impure (\$i \$n \$d) [?if [> \$i \$n] [then \$d] [else [\$loop [+ \$i 1] \$n [+ \$d [\$one \$i]]]]]]\n[\$loop 1 300 0]'
	}
	w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
	c := run_arm(cx, sh, 'CX_NATIVE=0', dir, 'C0')
	assert c.rc == w.rc && c.file == w.file, 'file ${c.file.len} bytes vs walker ${w.file.len}'
	assert c.out == w.out && c.out.contains('300'), 'stdout `${c.out}` vs walker `${w.out}`'
	assert c.stats['walk_depth'] > 0, 'no walker call read: ${c.raw#[..300]}'
	assert c.stats['walk_depth'] < 10, 'the walker nested the loop ${c.stats['walk_depth']} levels deep: ${c.raw#[..300]}'
}

// https://github.com/cx-home/cx-core-code/issues/426 (test 2 / D2 alone): a def
// the tree refuses before its run is the walker's tail loop, not an ordinary
// call nested one level per iteration up to compiled_tail_depth (200). A typed
// def under --strict is refused on every call (cd_tree_refuses), with native
// on or off and whatever D1 does; the bail rule is the same refusal. The
// deepest call level of the walker's impure def calls stays under 10 over 300
// iterations. Red on core main b8fae7fb0 (walk_depth=201).
fn test_a_tail_loop_the_tree_refuses_stays_flat_on_the_walker() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_flat426')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := Shape{
		name: 'F426strict'
		step: 'W'
		neff: 600
		what: 'a self-tail loop of 300 hops of a typed impure def under --strict'
		prog: '[?def one impure (\$i) [?let [= \$a [\$io-append-file \'@P@\' [?str \'a{\$i};\']]] [= \$b [\$io-append-file \'@P@\' \'b;\']] 1]]\n[?def loop impure (\$i::int \$n \$d) [?if [> \$i \$n] [then \$d] [else [\$loop [+ \$i 1] \$n [+ \$d [\$one \$i]]]]]]\n[\$loop 1 300 0]'
	}
	w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
	assert w.rc == 0 && w.out.contains('300'), 'walker: rc ${w.rc} `${w.out}`'
	for tag, envs in {
		'C':  ''
		'C0': 'CX_NATIVE=0'
	} {
		b := run_arm(cx, sh, envs, dir, tag)
		assert b.rc == w.rc && b.file == w.file, '${tag}: file ${b.file.len} bytes vs walker ${w.file.len}'
		assert b.out == w.out, '${tag}: stdout `${b.out}` vs walker `${w.out}`'
		assert b.stats['walk_depth'] > 0, '${tag}: no walker call read: ${b.raw#[..300]}'
		assert b.stats['walk_depth'] < 10, '${tag}: the walker nested the loop ${b.stats['walk_depth']} levels deep: ${b.raw#[..300]}'
	}
}

// https://github.com/cx-home/cx-core-code/issues/426 (test 4, restated for D2
// alone): with native code off, an impure def that writes eight lines through
// an io handle verb's forwarder ([\$io:write-line], forward_io_verbs) leaves the
// walker's file and answer, and the eight writes are not a run each. Without D1
// its [\$io:open] (an impure def that is no forwarder) still goes to the
// forwarder arm and bails the run once (bails=1 on c82f74290 with and without
// this fix): D2 does not change the arm, so the row asserts no bail count.
// One bail is far from the bail rule (bailrule:0).
fn test_a_native_off_forwarder_def_leaves_the_walkers_file() {
	cx := testenv.cx_bin()
	dir := tmp_dir('ide_fwd426')
	defer {
		os.rmdir_all(dir) or {}
	}
	sh := Shape{
		name: 'W426'
		step: 'A'
		neff: 8
		what: 'an impure def writing 8 lines through the io library handle verb under CX_NATIVE=0'
		prog: '[?lib \'cx-stdlib/io\' as=io]\n[?def w impure (\$n) [?let [= \$h [\$io:open \'@P@\' "w"]] [= \$a1 [\$io:write-line \$h \'l1\']] [= \$a2 [\$io:write-line \$h \'l2\']] [= \$a3 [\$io:write-line \$h \'l3\']] [= \$a4 [\$io:write-line \$h \'l4\']] [= \$a5 [\$io:write-line \$h \'l5\']] [= \$a6 [\$io:write-line \$h \'l6\']] [= \$a7 [\$io:write-line \$h \'l7\']] [= \$a8 [\$io:write-line \$h \'l8\']] [= \$c [\$io:close \$h]] \$n]]\n[\$w 8]'
	}
	w := run_arm(cx, sh, 'CX_COMPILED_DEFS=0', dir, 'W')
	c := run_arm(cx, sh, 'CX_NATIVE=0', dir, 'C0')
	assert w.rc == 0 && w.file.contains('l8'), 'walker: rc ${w.rc} `${w.out}`'
	assert c.rc == w.rc && c.file == w.file, 'file ${c.file.len} bytes vs walker ${w.file.len}'
	assert c.out == w.out, 'stdout `${c.out}` vs walker `${w.out}`'
	assert c.raw.contains('bailrule:0,'), 'the bail rule took the def: ${c.raw#[..300]}'
	assert c.stats['impure_tree_runs'] < 8, 'a run per forwarder call: ${c.raw#[..300]}'
}
