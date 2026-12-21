module grading

import os

// unfaithful_test.v — cx-private#2038 (the owner's ruling of 11-16: the x86-64
// suite is read under Rosetta; a case the emulator cannot run faithfully is
// listed with its reason and re-read when real hardware exists). The list is
// CX_CORPUS_UNFAITHFUL='<case id>[, <case id>…] : <why>', set only by the
// Linux step's x86-64 arm; a listed case is reported SKIP with the reason,
// counted apart from pass and fail, never silently dropped; an unlisted case
// is graded as before; a shapeless value (no reason) is refused, not ignored.

fn test_the_list_reads_its_ids_then_the_one_reason_after_the_first_colon() {
	os.setenv('CX_CORPUS_UNFAITHFUL', 'process-102-a, process-129-b : cx-private#2038: Rosetta loses the exec failure',
		true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
	}
	u := unfaithful_from_env() or { panic(err) }
	assert u.len == 2
	assert u['process-102-a'] == 'cx-private#2038: Rosetta loses the exec failure'
	assert u['process-129-b'] == 'cx-private#2038: Rosetta loses the exec failure'
}

fn test_each_line_is_its_own_entry_with_its_own_reason() {
	// the checked-in list (cx-private registry/unfaithful.cxd) has one row per
	// case with its own reason; the Linux step emits one line per case
	os.setenv('CX_CORPUS_UNFAITHFUL', 'process-102-a : cx-private#2038: the exec failure is lost\n\nprocess-129-b : cx-private#2038: the emulator\'s descriptors\n',
		true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
	}
	u := unfaithful_from_env() or { panic(err) }
	assert u.len == 2
	assert u['process-102-a'] == 'cx-private#2038: the exec failure is lost'
	assert u['process-129-b'] == "cx-private#2038: the emulator's descriptors"
}

fn test_an_unset_list_marks_nothing() {
	os.unsetenv('CX_CORPUS_UNFAITHFUL')
	u := unfaithful_from_env() or { panic(err) }
	assert u.len == 0
}

fn test_a_list_without_a_reason_is_refused() {
	os.setenv('CX_CORPUS_UNFAITHFUL', 'process-102-a, process-103-a', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
	}
	if _ := unfaithful_from_env() {
		assert false, 'a list with no reason was accepted'
	} else {
		assert err.msg().contains('CX_CORPUS_UNFAITHFUL')
	}
	os.setenv('CX_CORPUS_UNFAITHFUL', ' : a reason with no case', true)
	if _ := unfaithful_from_env() {
		assert false, 'a reason with no case id was accepted'
	} else {
		assert err.msg().contains('CX_CORPUS_UNFAITHFUL')
	}
}

fn test_a_listed_case_is_reported_skip_with_its_reason_and_the_rest_are_graded() {
	os.setenv('CX_CORPUS_UNFAITHFUL', 'u-1 : cx-private#2038: the emulator', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
	}
	cases := [
		Case{
			name: 'u-1'
			gate: 'enforced'
		},
		Case{
			name:    'p-1'
			pending: 'elsewhere'
		},
	]
	vs := grade_cases(cases, Options{})
	assert vs.len == 2
	assert vs[0].id == 'u-1'
	assert vs[0].status == 'skip'
	assert vs[0].note == 'unfaithful on this host (cx-private#2038: the emulator)'
	assert vs[1].status == 'skip'
	assert vs[1].note == 'pending: elsewhere'
	// a skipped row never fails the file
	assert report('unfaithful_test', vs, true) == true
}

// ── the program lane (cx-private#2038, box-1's read of 23:5x ET 11-16) ───────
//
// Every case the list was written for is a PROGRAM case (`[in-code …]`): the
// five process.cxd rows. The verb's merge took the program lane's verdict over
// the document lane's, so a listed program case still graded FAIL on the host
// that lists it (`process.cxd: 125 passed, 5 failed, 0 skipped`). A listed id
// is SKIP with its why whichever lane grades it; an unlisted case keeps the
// program lane's verdict, a FAIL included.

// FailListedLane is a program lane that fails the case named `fails` and
// passes every other program case — the shape of the x86-64 read, where the
// lane runs the listed case and the emulator loses what the case checks.
struct FailListedLane {
	fails string
}

fn (l FailListedLane) grade(path string, gates string, suite string, manual_clock bool) []Verdict {
	mut out := []Verdict{}
	for t in parse_suite(path) {
		if !is_program_eval_case(t) {
			out << Verdict{}
		} else if t.name == l.fails {
			out << Verdict{
				id:     t.name
				status: 'fail'
				lines:  ['the emulator lost the exec failure']
			}
		} else {
			out << Verdict{
				id:     t.name
				status: 'pass'
			}
		}
	}
	return out
}

fn write_program_suite(name string) string {
	path := os.join_path(os.vtmp_dir(), 'uf_${os.getpid()}_${name}.cxd')
	os.write_file(path, "[test-suite name=uf-program ring=0
 [case id=uf-prog-1-listed level=core gate=enforced
  [in-code [#
(1)
#]]
  [out-text [#
1
#]]
 ]
 [case id=uf-prog-2-unlisted level=core gate=enforced
  [in-code [#
(2)
#]]
  [out-text [#
2
#]]
 ]
]
") or {
		panic(err)
	}
	return path
}

fn test_a_listed_program_case_is_skip_not_the_program_lanes_fail() {
	path := write_program_suite('listed')
	os.setenv('CX_CORPUS_UNFAITHFUL', 'uf-prog-1-listed : cx-private#2038: the emulator', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
		os.rm(path) or {}
	}
	// the lane FAILs the listed case and passes the other: the file is green
	// because the listed case is SKIP, not because a FAIL was dropped
	assert grade_one_corpus_file(path, '', '', false, true, false, FailListedLane{ fails: 'uf-prog-1-listed' }) == true
}

fn test_an_unlisted_program_case_keeps_the_program_lanes_fail() {
	path := write_program_suite('unlisted')
	os.setenv('CX_CORPUS_UNFAITHFUL', 'uf-prog-1-listed : cx-private#2038: the emulator', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
		os.rm(path) or {}
	}
	assert grade_one_corpus_file(path, '', '', false, true, false, FailListedLane{ fails: 'uf-prog-2-unlisted' }) == false
	// and with no list at all, the listed case's FAIL is a FAIL again
	os.unsetenv('CX_CORPUS_UNFAITHFUL')
	assert grade_one_corpus_file(path, '', '', false, true, false, FailListedLane{ fails: 'uf-prog-1-listed' }) == false
}

fn test_the_skip_row_matches_a_titled_case_by_its_id_and_carries_the_why() {
	u := {
		'uf-prog-1-listed': 'cx-private#2038: the emulator'
	}
	v := unfaithful_verdict('uf-prog-1-listed the stage is gone at exec', u) or {
		panic('a titled case was not matched by its id')
	}
	assert v.id == 'uf-prog-1-listed the stage is gone at exec'
	assert v.status == 'skip'
	assert v.note == 'unfaithful on this host (cx-private#2038: the emulator)'
	if _ := unfaithful_verdict('uf-prog-2-unlisted', u) {
		assert false, 'an unlisted case was marked'
	}
	// counted apart: a SKIP row never fails the file, a FAIL beside it still does
	assert report('uf_skip_counted', [v, Verdict{ id: 'p', status: 'pass' }], true) == true
	assert report('uf_fail_kept', [v, Verdict{ id: 'f', status: 'fail' }], true) == false
}
