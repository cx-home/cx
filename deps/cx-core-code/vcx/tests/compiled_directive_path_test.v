module main

import os
import testenv

// compiled_directive_path_test.v — a directive that carries a trailing path
// inside a def ([?else A B]/step, [?if …]/step, [?match …]/step, [?let …]/step)
// answers what the walker answers: the step is taken
// (https://github.com/cx-home/cx-core-code/issues/430). The compiled tree
// built the directive's node and dropped the path — the def answered the
// form's own value, one element where the step selects two children or none.
// Under [?to-sequence …] the one-element answer of
// https://github.com/cx-home/cx-core-code/issues/413 P3 made that a
// one-item sequence (cx-platform-flow's migration status read a todo row in
// a directory that holds none). Rows: each form alone and under
// [?to-sequence], pure and impure ([?else] e3 / e4, [?if] i3 / i4), in a [?for]
// source; over an element with two matching children (2) and over one with
// none (0).

const directive_path_program = r'[?def e1 pure [returns any] ($e) [?else $e [x]]/todo]
[?def i1 pure [returns any] ($e) [?if true [then $e] [else [x]]]/todo]
[?def m1 pure [returns any] ($e) [?match $e [case [todos] $e] [else [x]]]/todo]
[?def l1 pure [returns any] ($e) [?let [= $v $e] $v]/todo]
[?def e2 pure [returns any] ($e) [?to-sequence [?else $e [x]]/todo]]
[?def i2 pure [returns any] ($e) [?to-sequence [?if true [then $e] [else [x]]]/todo]]
[?def m2 pure [returns any] ($e) [?to-sequence [?match $e [case [todos] $e] [else [x]]]/todo]]
[?def l2 pure [returns any] ($e) [?to-sequence [?let [= $v $e] $v]/todo]]
[?def e3 [returns any] ($e) [?else $e [x]]/todo]
[?def e4 [returns any] ($e) [?to-sequence [?for [in $t [?to-sequence [?else $e [x]]/todo]] [yield [$string $t@file]]]]]
[?def i3 [returns any] ($e) [?if true [then $e] [else [x]]]/todo]
[?def i4 [returns any] ($e) [?to-sequence [?if true [then $e] [else [x]]]/todo]]
[?def n pure [returns any] ($v) [$count [?to-sequence $v]]]
[?let [= $o [todos [todo file=a] [todo file=b]]] [= $z [todos count=0]]
  [r e1=[$n [$e1 $o]] i1=[$n [$i1 $o]] m1=[$n [$m1 $o]] l1=[$n [$l1 $o]] e2=[$n [$e2 $o]] i2=[$n [$i2 $o]] m2=[$n [$m2 $o]] l2=[$n [$l2 $o]] e3=[$n [$e3 $o]] e4=[$n [$e4 $o]] i3=[$n [$i3 $o]] i4=[$n [$i4 $o]]
     ze1=[$n [$e1 $z]] zi1=[$n [$i1 $z]] zm1=[$n [$m1 $z]] zl1=[$n [$l1 $z]] ze2=[$n [$e2 $z]] zi2=[$n [$i2 $z]] zm2=[$n [$m2 $z]] zl2=[$n [$l2 $z]] ze3=[$n [$e3 $z]] ze4=[$n [$e4 $z]] zi3=[$n [$i3 $z]] zi4=[$n [$i4 $z]]]]'

const directive_path_answer = '[r e1=2 i1=2 m1=2 l1=2 e2=2 i2=2 m2=2 l2=2 e3=2 e4=2 i3=2 i4=2 ze1=0 zi1=0 zm1=0 zl1=0 ze2=0 zi2=0 zm2=0 zl2=0 ze3=0 ze4=0 zi3=0 zi4=0]'

fn directive_path_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(directive_path_program)}')
}

fn test_a_directive_with_a_trailing_path_takes_the_step_in_a_def() {
	walker := directive_path_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.trim_space() == directive_path_answer, 'walker ${walker.output}'
	compiled := directive_path_run('CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output.trim_space() == directive_path_answer, 'compiled ${compiled.output} vs walker ${walker.output}'
	plain := directive_path_run('')
	assert plain.exit_code == 0, plain.output
	assert plain.output.trim_space() == directive_path_answer, 'default tiers ${plain.output} vs walker ${walker.output}'
}
