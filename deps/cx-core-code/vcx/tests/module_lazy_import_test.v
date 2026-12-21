module main

// module_lazy_import_test.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P1 (design issuecomment-7537354493, cause C1): a bundled module
// loaded heads-only binds each of its `[?lib]` imports by name, and the
// imported module is loaded — its text parsed, its heads kept, its scope
// built — only when a def or const of the importer first reaches it. Before,
// `[?lib 'cx-platform/connector']` loaded all 27 of connector's imports (30
// module parses, ~4 MB of the by-name load's 16 MB) at the importer's own
// load, used or not.
//
// Rows (each a `cx` run, CX_NATIVE=0, CX_START_TRACE=1 naming each module
// load on stderr):
//   a. a load-only program loads none of the imports no module const of
//      connector reaches (the protocol adapters: ftp, sftp, imap, smtp,
//      soap, graphql, openpgp);
//   b. a program calling a member of one of those imports through
//      connector's transitive alias loads it at that call and answers what
//      the eager load (CX_LAZY_IMPORTS=0) answers;
//   c. CX_LAZY_IMPORTS=0 still loads every import at the importer's load
//      (the A/B arm of the row).
import os
import testenv

const mli_unreached = ['cx-platform/ftp', 'cx-platform/sftp', 'cx-platform/imap', 'cx-platform/smtp',
	'cx-stdlib/soap', 'cx-stdlib/graphql', 'cx-stdlib/openpgp']

struct MliRun {
	out    string
	err    string
	loaded []string
}

fn mli_run(tag string, prog string, lazy bool) MliRun {
	dir := os.join_path(os.temp_dir(), 'cx-mli-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, 'p.cx')
	os.write_file(p, prog) or { panic(err) }
	errf := os.join_path(dir, 'err.txt')
	// the lazy arm sets the switch itself: a run of this file under CX_LAZY_IMPORTS=0
	// (the eager A/B arm of the suite) still reads both arms (cx-core-code#378)
	off := if lazy { 'CX_LAZY_IMPORTS=1 ' } else { 'CX_LAZY_IMPORTS=0 ' }
	cmd := 'cd ${os.quoted_path(dir)} && ${off}CX_NATIVE=0 CX_START_TRACE=1 ${os.quoted_path(testenv.cx_bin())} p.cx 2> ${os.quoted_path(errf)}'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	e := os.read_file(errf) or { '' }
	mut loaded := []string{}
	for line in e.split_into_lines() {
		if line.starts_with('cx-start: module load ') {
			loaded << line.all_after('cx-start: module load ').all_before(' ')
		}
	}
	os.rmdir_all(dir) or {}
	return MliRun{
		out:    r.output
		err:    e
		loaded: loaded
	}
}

const mli_load_only = "[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env']
[\$env:write-line \"x\"]
"

const mli_call = "[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env']
[\$env:write-line [\$soap:emit [\$soap:envelope [body]]]]
"

fn test_a_a_load_only_program_loads_no_import_its_consts_do_not_reach() {
	r := mli_run('a', mli_load_only, true)
	assert r.out.starts_with('x'), 'the program ran: ${r.out} ${r.err.len}'
	assert 'cx-platform/connector' in r.loaded, 'the trace names the module loads: ${r.loaded}'
	for m in mli_unreached {
		assert m !in r.loaded, '${m} is loaded by a program that reaches nothing of it: ${r.loaded}'
	}
}

fn test_b_an_import_loads_at_its_first_use_and_answers_as_the_eager_load() {
	lazy := mli_run('b1', mli_call, true)
	eager := mli_run('b0', mli_call, false)
	assert lazy.out == eager.out, 'lazy ${lazy.out} vs eager ${eager.out}'
	assert lazy.out.trim_space().len > 0
	assert 'cx-stdlib/soap' in lazy.loaded, 'the call loads soap: ${lazy.loaded}'
	for m in mli_unreached {
		if m != 'cx-stdlib/soap' {
			assert m !in lazy.loaded, '${m} is loaded by a program that calls only soap: ${lazy.loaded}'
		}
	}
}

fn test_c_the_eager_arm_loads_every_import() {
	r := mli_run('c', mli_load_only, false)
	for m in mli_unreached {
		assert m in r.loaded, 'CX_LAZY_IMPORTS=0 loads ${m}: ${r.loaded}'
	}
}
