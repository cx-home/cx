module main

// const_lazy_read_test.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P2 (design issuecomment-7537354493, cause C4): a bundled module whose
// every [?const] is pure has its consts evaluated at the first read — the
// first force of one of its defs, or a read of one of its consts — not at
// [?lib]. Before, `[?lib 'cx-platform/connector']` evaluated
// `c--adapter-table` (26 defs forced) at its own load: ~1.9 MB and 8-24 ms of
// a program that calls nothing of it.
//
// Rows (each a `cx` run, CX_NATIVE=0, CX_START_TRACE=1):
//   a. a load-only program evaluates none of connector's consts (no `scope
//      const cx-platform/connector:` mark); the eager arm (CX_LAZY_CONSTS=0)
//      evaluates them at the load;
//   b. a program calling a connector def runs the const pass at that call
//      (`const force` mark) and prints what the eager arm prints.
import os
import testenv

struct ClrRun {
	out    string
	err    string
	consts int
	forced bool
}

fn clr_run(tag string, prog string, lazy bool) ClrRun {
	dir := os.join_path(os.temp_dir(), 'cx-clr-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, 'p.cx')
	os.write_file(p, prog) or { panic(err) }
	errf := os.join_path(dir, 'err.txt')
	off := if lazy { '' } else { 'CX_LAZY_CONSTS=0 ' }
	// an empty HOME of its own for each run: a warm ~/.cache keeps the connector's const
	// values beside the cached image, and a run that reads them evaluates no const — the
	// eager arm then counts 0 and the counts below say nothing
	// (https://github.com/cx-home/cx-private/issues/2187)
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	own := 'HOME=${os.quoted_path(home)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(home, '.cache'))} '
	cmd := 'cd ${os.quoted_path(dir)} && ${own}${off}CX_NATIVE=0 CX_START_TRACE=1 ${os.quoted_path(testenv.cx_bin())} p.cx 2> ${os.quoted_path(errf)}'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	e := os.read_file(errf) or { '' }
	mut n := 0
	mut forced := false
	for line in e.split_into_lines() {
		if line.starts_with('cx-start: scope const cx-platform/connector:') {
			n++
		} else if line.starts_with('cx-start: const force cx-platform/connector ') {
			forced = true
		}
	}
	os.rmdir_all(dir) or {}
	return ClrRun{
		out:    r.output
		err:    e
		consts: n
		forced: forced
	}
}

const clr_load_only = "[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env']
[\$env:write-line \"x\"]
"

const clr_call = "[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env']
[\$env:write-line [\$string [\$connector:schema-of [response [status 200]]]]]
"

fn test_a_a_load_only_program_evaluates_no_const() {
	lazy := clr_run('a1', clr_load_only, true)
	eager := clr_run('a0', clr_load_only, false)
	assert lazy.out.starts_with('x'), 'the program ran: ${lazy.out}'
	assert lazy.out == eager.out
	assert eager.consts > 0, 'the eager arm evaluates connector consts at the load'
	assert lazy.consts == 0, 'a load-only program evaluated ${lazy.consts} connector consts'
}

fn test_b_a_call_runs_the_const_pass_and_answers_as_the_eager_load() {
	lazy := clr_run('b1', clr_call, true)
	eager := clr_run('b0', clr_call, false)
	assert lazy.out == eager.out, 'lazy ${lazy.out} vs eager ${eager.out}'
	assert lazy.forced, 'the call ran the const pass: ${lazy.err.len}'
	assert lazy.consts == eager.consts, 'the pass evaluates every const: ${lazy.consts} vs ${eager.consts}'
}
