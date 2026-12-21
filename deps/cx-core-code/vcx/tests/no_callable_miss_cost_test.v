module main

import os
import time
import testenv

// no_callable_miss_cost_test.v — cx-core-code#233: building the E_NO_CALLABLE
// refusal (code.md §9.4, CXER0136) costs O(1) in the number of defs in scope.
// Its "did you mean" tail is an edit-distance scan of every callable, and it
// was made per refusal: a [?for] of 20,000 misses over 5,000 defs ran past
// 60 s (2,000 misses: 0.01 s with no defs, 6.10 s over 2,000 defs). The tail
// is now read once per name and table pair (vcx/code/no_callable_tail.v).

const miss_defs = 5000

const miss_items = 20000

// BUDGET_NOTE: the run is the defs' load plus 20,000 refusals: 0.10 s on the
// dev build at load1 18, against more than 20 s of CPU (ulimit) on de08ee624's
// core with lever 7 (cx-l7-pgo) and more than 60 s in the issue
const miss_budget_ms = i64(10_000)

fn test_twenty_thousand_misses_over_five_thousand_defs_run_in_budget() {
	mut sb := []string{}
	for k in 0 .. miss_defs {
		sb << '[?def helper-fn-${k} (\$x) [+ \$x ${k}]]'
	}
	sb << '[\$count [?for [in \$i [\$range 1 ${miss_items}]] [yield [\$str \$i]]]]'
	dir := os.join_path(os.temp_dir(), 'cx-233-miss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'miss.cx')
	os.write_file(path, sb.join('\n')) or { panic(err) }
	sw := time.new_stopwatch()
	r := os.execute('${os.quoted_path(testenv.cx_bin())} ${os.quoted_path(path)}')
	ms := sw.elapsed().milliseconds()
	assert r.output.trim_space().ends_with('${miss_items}'), r.output
	assert ms < miss_budget_ms, '${miss_items} misses over ${miss_defs} defs took ${ms} ms (budget ${miss_budget_ms} ms)'
	// the refusal still names the near callable
	p2 := os.join_path(dir, 'near.cx')
	os.write_file(p2, '[?def helper-fn-x (\$x) \$x]\n[\$helper-fn-y 1]') or { panic(err) }
	r2 := os.execute('${os.quoted_path(testenv.cx_bin())} ${os.quoted_path(p2)}')
	assert r2.output.contains('did you mean `helper-fn-x`'), r2.output
}
