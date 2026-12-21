module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// count_comprehension_test.v — cx-examples#249 (code.md §6.5 `count`): `$count`
// of a [?for] in a compiled def counts the comprehension's items as its yields
// are made and holds none of them — the count of the answer the comprehension
// would build (an empty yield is no item; a yield whose count is not its own
// one item, a sequence or an err, takes the walker's answer). Before, the
// answer was built and then counted: k-nucleotide's five occurrence counts at
// fasta 25,000,000 kept 1.97M matching windows (86 MB live) until each ended.
// Each program's answer is compared with the same comprehension counted at the
// top level (the walker's [?for] and $count).

const cc_n = 8_000_000

const cc_budget_bytes = i64(120_000_000)

fn cc_run(cx string, prog string) (int, string) {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	return res.exit_code, res.output.trim_space()
}

fn cc_no_at(s string) string {
	i := s.index("at='") or { return s }
	k := s[i + 4..].index("'") or { return s }
	return s[..i] + cc_no_at(s[i + 4 + k + 1..])
}

fn test_count_of_a_comprehension_is_its_answer_count() {
	cx := testenv.cx_bin()
	// [comprehension over $n, n, the count when it answers ('' = compare only)]
	cases := [
		['[?for [in \$i [\$range 1 \$n]] [where [= [% \$i 3] 0]] [yield \$i]]', '30', '10'],
		['[?for [in \$i [\$range 1 \$n]] [yield [?match \$i [case 3 ()] [else \$i]]]]', '10', '9'],
		['[?for [in \$i [\$range 1 \$n]] [yield (\$i, \$i)]]', '10', ''],
		['[?for [in \$i [\$range 1 \$n]] [yield [?match \$i [case 4 [err code=x message=four]] [else \$i]]]]', '10', ''],
		['[?for [in \$i [\$range 1 \$n]] [in \$j [\$range 1 \$i]] [yield [a]]]', '6', '21'],
		['[?for [in \$i [\$range 1 \$n]] [where [> \$i 100]] [yield \$i]]', '5', '0'],
	]
	for cs in cases {
		def_rc, in_def := cc_run(cx, '[?def c (\$n) [\$count ${cs[0]}]] [\$c ${cs[1]}]')
		top_rc, top := cc_run(cx, '[?let [= \$n ${cs[1]}] [\$count ${cs[0]}]]')
		assert def_rc == top_rc && cc_no_at(in_def) == cc_no_at(top), 'count of ${cs[0]} at ${cs[1]} in a def: rc ${def_rc} ${in_def} against the top level: rc ${top_rc} ${top}'
		if cs[2] != '' {
			assert def_rc == 0 && in_def == cs[2], 'count of ${cs[0]} at ${cs[1]}: ${in_def}'
		}
	}
}

fn test_count_of_a_comprehension_holds_no_items() {
	cx := testenv.cx_bin()
	rc, n := cc_run(cx, "[?lib 'cx-stdlib/strings' as=str] [?def c (\$n) [\$count [?for [in \$i [\$range 1 \$n]] [where [= [% \$i 2] 0]] [yield [\$str:repeat 'x' 40]]]]] [\$c ${cc_n}]")
	assert rc == 0 && n == '${cc_n / 2}', n
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < cc_budget_bytes, 'a counted comprehension peaked at ${peak} B resident (budget ${cc_budget_bytes} B; cx ${cx})'
}
