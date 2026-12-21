module code

import os

// stdlib_openpgp_test.v: conformance/stdlib/openpgp.cxd run through the evaluator
// (openpgp.md §7; cx-core-code#158).

struct PgpCase {
	id   string
	src   string
	out   string
	err   string
	grant []string
}

fn openpgp_corpus() []PgpCase {
	path := os.join_path(os.dir(os.dir(os.dir(@FILE))), 'conformance', 'stdlib', 'openpgp.cxd')
	text := os.read_file(path) or { panic(err) }
	mut cases := []PgpCase{}
	for part in text.split(' [case id=')[1..] {
		id := part.all_before(' ')
		src := part.all_after('[in-code [#\n').all_before('\n#]]')
		// the case's grant= is the capability set it runs under (openpgp.md §8), as `cx corpus` grants it
		head := part.all_before('\n')
		grant := if head.contains("grant='") { head.all_after("grant='").all_before("'").fields() } else { []string{} }
		if part.contains('[out-err [# ') {
			cases << PgpCase{
				id:    id
				src:   src
				err:   part.all_after('[out-err [# ').all_before(' #]]')
				grant: grant
			}
		} else {
			cases << PgpCase{
				id:    id
				src:   src
				grant: grant
				out:   if part.contains('[out-text [#\n') {
					part.all_after('[out-text [#\n').all_before('\n#]]')
				} else {
					part.all_after('[out-text [# ').all_before(' #]]')
				}
			}
		}
	}
	return cases
}

fn pgp_eval(prog string) string {
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_openpgp_corpus_answers_as_written() {
	caps_set_all()
	effects_trace_disable()
	cases := openpgp_corpus()
	assert cases.len >= 7
	mut bad := []string{}
	for c in cases {
		caps_set_list(c.grant) or { panic(err) }
		got := pgp_eval(c.src).trim_space()
		if c.err != '' {
			if !got.contains(c.err) {
				bad << '${c.id}: expected ${c.err}, got ${got}'
			}
		} else if got != c.out {
			bad << '${c.id}:\n  expected ${c.out}\n  got      ${got}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

