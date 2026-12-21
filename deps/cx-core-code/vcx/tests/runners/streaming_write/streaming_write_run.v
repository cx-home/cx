module main

import os
import fixtures
import grading

// streaming_write.cxd V runner — closes corpus-audit gap G12 (pre-I2): the
// 17-case streaming-write family (incl. the W001–W013 negative contract) was
// driven ONLY by the python/go/rust FFI harnesses; the reference
// implementation itself had no lane. This runner drives the V-native
// CxEventsWriter (vcx/cx/events_writer.v — the same engine the C ABI wraps)
// and grades with the exact semantics of lang/python/conformance.py's
// run_streaming_write_test, so the V lane and the binding lanes can never
// disagree about what a fixture means.
//
// Usage: v run streaming_write_run.v ../deps/cx-core-data/conformance/streaming_write.cxd

// run_case grades one case with the core `cx corpus` shares (RULED: RS-31,
// D55c): the case logic moved, unchanged, into vcx/corpus/streaming, and with
// D56a into cx-core-data's `grading` module (the pin's vcx/grading/streaming.v).
fn run_case(c fixtures.FixtureCase) []string {
	return grading.grade_case(c.sections)
}

fn main() {
	path := if os.args.len > 1 { os.args[1] } else { 'deps/cx-core-data/conformance/streaming_write.cxd' }
	cases := fixtures.load_fixtures(path)
	if cases.len == 0 {
		eprintln('no cases loaded from ${path}')
		exit(2)
	}
	mut passed := 0
	mut failed := 0
	for c in cases {
		failures := run_case(c)
		if failures.len == 0 {
			println('PASS ${c.name}')
			passed++
		} else {
			failed++
			println('FAIL ${c.name}')
			for f in failures {
				println('  ${f}')
			}
		}
	}
	println('${path}: ${passed} passed, ${failed} failed')
	if failed > 0 {
		exit(1)
	}
}
