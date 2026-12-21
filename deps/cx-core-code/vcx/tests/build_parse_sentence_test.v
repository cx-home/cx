module main

import os
import testenv

// build_parse_sentence_test.v — cx-private#2049 (box-2 ruling (a), #1354): a
// program that does not parse is refused by `cx build` with the sentence
// `cx PROG.cx` gives, byte for byte. The build printed the parser's own text and
// dropped the run's `parse: ` lead (conformance program-array-203 under
// #2049's harness: the same code and position, a different sentence).

const bps_prog = '[?let [= \$z 0] [web, prod]]\n'

// bps_sentence is a refusal line from its first `cx-err:` to the line's end
fn bps_sentence(out string) string {
	at := out.index('cx-err:') or { return '' }
	tail := out[at..]
	end := tail.index('\n') or { tail.len }
	return tail[..end]
}

fn test_cx_build_refuses_a_program_that_does_not_parse_with_the_runs_sentence() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-2049-parse-sentence-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'prog.cx')
	out := os.join_path(dir, 'prog')
	os.write_file(prog, bps_prog) or { panic(err) }
	direct := os.execute('${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert direct.exit_code != 0, 'cx runs the program: ${direct.output}'
	want := bps_sentence(direct.output)
	assert want != '', direct.output
	assert want.contains('bareword'), want
	built := os.execute('${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert built.exit_code != 0, 'cx build accepted the program: ${built.output}'
	assert !os.exists(out), 'cx build wrote an executable'
	assert bps_sentence(built.output) == want, 'cx build: ${built.output}\ncx: ${direct.output}'
}
