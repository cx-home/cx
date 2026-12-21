module main

// Runner for conformance/fmt.cxd (G6, authored at the I3 open of the
// partition campaign). The per-case battery — the byte pin, formatting.md §1
// purity, §7 idempotence and the #980 byte-level termination contract — moved,
// unchanged, into vcx/corpus/fmtlane (RULED: RS-31, D55c) and from there into
// cx-core-data's `grading` module (D56a), so `cx corpus`
// grades fmt.cxd with the SAME code this runner does; its header says what each
// check is and why. This file keeps its suite loop and its output,
// byte-identical: every failure as `FAIL <name><suffix>` on stderr, a case with
// no data reading as a NOTE on stdout, and the counted summary.

import os
import xap as _
import fixtures
import grading

fn main() {
	if os.args.len < 2 {
		eprintln('Usage: fmt_conform <fmt.cxd>')
		exit(2)
	}
	path := os.args[1]
	mut passed := 0
	mut failed := 0
	mut no_data := 0
	for c in fixtures.load_fixtures(path) {
		g := grading.grade_fmt(c.sections)
		if g.no_data != '' {
			println('NOTE ${c.name} (purity): the input has NO data reading (${g.no_data}) — §1 purity is outside the clause (formatting.md §7)')
			no_data++
		}
		if g.failures.len == 0 {
			passed++
			continue
		}
		for f in g.failures {
			eprintln('FAIL ${c.name}${f}')
		}
		failed++
	}
	println('${path}: ${passed} passed, ${failed} failed, ${no_data} with no data reading (§1 purity outside the clause)')
	if failed > 0 { exit(1) }
}
