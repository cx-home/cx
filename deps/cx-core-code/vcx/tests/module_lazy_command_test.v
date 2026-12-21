module main

// module_lazy_command_test.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P4 (design issuecomment-7537354493, cause C3; detail
// issuecomment-7538986285): a bundled module's plain command (a def with
// [effects …], not idempotent, no [compensates]) is built lazily as a pure
// def is — its body parse, its command metadata and its contract check wait
// for its first force. Before, module_def_lazy_ok refused every command, and
// `[?lib 'cx-platform/connector']` parsed each command's whole def and body at
// its own load (the `program parse` marks before `scope defs
// cx-platform/connector`: ~2 MB of the by-name load).
//
// Rows (each a `cx` run, CX_NATIVE=0, CX_START_TRACE=1):
//   a. a load-only program parses at most a quarter of the defs the eager arm
//      (CX_LAZY_COMMANDS=0) parses while connector's scope is built;
//   b. the eager arm still parses them (the A/B arm of the row), and both
//      arms print the same.
import os
import testenv

struct MlcRun {
	out    string
	parses int
}

fn mlc_run(tag string, prog string, lazy bool) MlcRun {
	dir := os.join_path(os.temp_dir(), 'cx-mlc-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, 'p.cx')
	os.write_file(p, prog) or { panic(err) }
	errf := os.join_path(dir, 'err.txt')
	off := if lazy { '' } else { 'CX_LAZY_COMMANDS=0 ' }
	cmd := 'cd ${os.quoted_path(dir)} && ${off}CX_NATIVE=0 CX_START_TRACE=1 ${os.quoted_path(testenv.cx_bin())} p.cx 2> ${os.quoted_path(errf)}'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	e := os.read_file(errf) or { '' }
	// the `program parse` marks while connector's scope is built: after its
	// `module load` mark, up to its `scope defs` mark
	mut inside := false
	mut n := 0
	for line in e.split_into_lines() {
		if line.starts_with('cx-start: module load cx-platform/connector ') {
			inside = true
		} else if line.starts_with('cx-start: scope defs cx-platform/connector ') {
			break
		} else if inside && line.starts_with('cx-start: program parse') {
			n++
		}
	}
	os.rmdir_all(dir) or {}
	return MlcRun{
		out:    r.output
		parses: n
	}
}

const mlc_load_only = "[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env']
[\$env:write-line \"x\"]
"

fn test_a_a_load_only_program_parses_no_plain_command() {
	lazy := mlc_run('a1', mlc_load_only, true)
	eager := mlc_run('a0', mlc_load_only, false)
	assert lazy.out == eager.out, 'lazy ${lazy.out} vs eager ${eager.out}'
	assert lazy.out.starts_with('x')
	assert eager.parses >= 20, 'the eager arm parses connector commands at load: ${eager.parses}'
	assert lazy.parses * 4 <= eager.parses, 'lazy ${lazy.parses} parses vs eager ${eager.parses}'
}
