module main

import os
import corpus
import tests.fixtures_grader as grader

// fixtures_unfaithful_test.v — cx-private#2038 (the owner's ruling of 11-16:
// the x86-64 suite is read under Rosetta; a case the emulator cannot run
// faithfully is listed with its reason in CX_CORPUS_UNFAITHFUL and re-read on
// real hardware). The list is cx-core-data's (grading.unfaithful_from_env: one
// '<case id>[, <case id>…] : <why>' per line, set only by the Linux step's
// x86-64 arm from cx-private registry/unfaithful.cxd). The program loop
// (corpus.grade_files) is what the fixture shards (`make fixtures`, the
// stdlib-N shards) and `cx corpus`'s program lane both run, and it never read
// the list: on the x86-64 read the five listed process.cxd cases failed again
// in shard stdlib-4. A listed case is SKIP with its why, counted apart from
// the cases that ran, never run; an unlisted case is graded as before.

const listed = 'uf-prog-1-listed'
const unlisted = 'uf-prog-2-unlisted'

// a suite of two program cases, each FAILING unless `pass` names it
fn write_suite(name string, pass string) string {
	path := os.join_path(os.vtmp_dir(), 'ufc_${os.getpid()}_${name}.cxd')
	mut cases := []string{}
	for id in [listed, unlisted] {
		want := if id == pass { '1' } else { '2' }
		cases << " [case id=${id} level=core gate=enforced
  [in-code [#
1
#]]
  [out-text [#
${want}
#]]
 ]"
	}
	os.write_file(path, '[test-suite name=uf-program ring=0\n${cases.join('\n')}\n]\n') or {
		panic(err)
	}
	return path
}

fn grade(path string) corpus.Outcome {
	return corpus.grade_files(corpus.Options{
		suite:   'stdlib'
		file_ms: false
		record:  true
	}, [path])
}

fn test_a_listed_case_is_skip_with_its_why_and_the_file_stays_green() {
	// the listed case FAILS when run; the unlisted one passes
	path := write_suite('listed', unlisted)
	os.setenv('CX_CORPUS_UNFAITHFUL', '${listed} : cx-private#2038: the emulator', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
		os.rm(path) or {}
	}
	o := grade(path)
	assert o.enforced.len == 0, 'a listed case failed the file: ${o.enforced}'
	// counted apart: only the unlisted case ran
	assert o.ran == 1
	rows := o.records.filter(it.id == listed)
	assert rows.len == 1
	assert rows[0].status == 'skip'
	assert rows[0].note == 'unfaithful on this host (cx-private#2038: the emulator)'
	assert o.unfaithful == ['${os.base(path)}/${listed}: cx-private#2038: the emulator']
}

fn test_an_unlisted_case_keeps_its_failure() {
	path := write_suite('unlisted', listed)
	os.setenv('CX_CORPUS_UNFAITHFUL', '${listed} : cx-private#2038: the emulator', true)
	defer {
		os.unsetenv('CX_CORPUS_UNFAITHFUL')
		os.rm(path) or {}
	}
	o := grade(path)
	assert o.enforced.len == 1
	assert o.enforced[0].contains(unlisted)
	// and with no list, the listed case is graded (and fails) again
	os.unsetenv('CX_CORPUS_UNFAITHFUL')
	p2 := write_suite('nolist', unlisted)
	defer {
		os.rm(p2) or {}
	}
	o2 := grade(p2)
	assert o2.ran == 2
	assert o2.enforced.len == 1
	assert o2.enforced[0].contains(listed)
}

fn test_the_shard_report_names_the_skip_and_the_shard_stays_green() {
	o := corpus.Outcome{
		ran:        129
		files:      1
		unfaithful: ['process.cxd/process-102-x: cx-private#2038: the emulator']
	}
	// the enforced count the shard asserts on: a SKIP row is not a failure
	assert grader.report_stdlib_outcome('uf', o) == 0
	with_fail := corpus.Outcome{
		ran:        129
		files:      1
		unfaithful: o.unfaithful
		enforced:   ['process.cxd/process-001: mismatch']
	}
	assert grader.report_stdlib_outcome('uf', with_fail) == 1
}
