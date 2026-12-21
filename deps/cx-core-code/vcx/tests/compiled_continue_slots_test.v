module main

import os
import testenv

// compiled_continue_slots_test.v — a compiled [continue] with one value per
// binding of its loop writes the loop's slots in place (cx-examples#23: the
// per-step array of the continue values was the loop step's one allocation).
// Every value is computed before any slot is written, so a value reading the
// old bindings sees them: a swap, a Fibonacci pair, a value that runs an inner
// [?loop] of its own (whose [continue] writes ITS slots), a [continue] under
// [?if] / [?let], a loop of one and of eight bindings, and a [continue] whose
// arity is not its loop's (the walker's refusal, unchanged). walker == compiled.

const continue_program = '[?def fib (\$n) [?loop [= \$i 0] [= \$a 0] [= \$b 1] [?if [>= \$i \$n] [then [break \$a]] [else [continue [+ \$i 1] \$b [+ \$a \$b]]]]]]
[?def swap (\$n) [?loop [= \$i 0] [= \$x 1] [= \$y 2] [?if [>= \$i \$n] [then [break [- [* \$x 10] \$y]]] [else [continue [+ \$i 1] \$y \$x]]]]]
[?def tri (\$n) [?loop [= \$i 0] [= \$s 0] [?if [>= \$i \$n] [then [break \$s]] [else [?let [= \$j [+ \$i 1]] [continue \$j [+ \$s [?loop [= \$k 0] [= \$t 0] [?if [> \$k \$j] [then [break \$t]] [else [continue [+ \$k 1] [+ \$t \$k]]]]]]]]]]]]
[?def one (\$n) [?loop [= \$i 0] [?if [>= \$i \$n] [then [break [* \$i 3]]] [else [continue [+ \$i 1]]]]]]
[?def eight (\$n) [?loop [= \$i 0] [= \$a 1] [= \$b 2] [= \$c 3] [= \$d 4] [= \$e 5] [= \$f 6] [= \$g 7] [?if [>= \$i \$n] [then [break [+ \$a [* 10 \$b] [* 100 \$c] [* 1000 \$g]]]] [else [continue [+ \$i 1] \$b \$c \$d \$e \$f \$g \$a]]]]]
[?def bad (\$n) [?loop [= \$i 0] [= \$s 0] [?if [>= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1]]]]]]
[?for [in \$n [\$range 0 9]] [yield ([\$fib \$n], [\$swap \$n], [\$tri \$n], [\$one \$n], [\$eight \$n], [?match [\$bad \$n] [case _::err \x27refused\x27] [else \x27answered\x27]])]]'

fn continue_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(continue_program)}')
}

fn test_a_compiled_continue_writes_its_loops_slots_as_the_walker_binds_them() {
	walker := continue_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := continue_run('CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	assert walker.output.contains('(34, 19, '), 'fib 9 / swap 9 not in the answer: ${walker.output}'
}
